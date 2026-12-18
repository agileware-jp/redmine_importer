# frozen_string_literal: true

require 'csv'
require 'tempfile'

MultipleIssuesForUniqueValue = Class.new(RuntimeError)
NoIssueForUniqueValue = Class.new(RuntimeError)
UnsupportedUniqueField = Class.new(RuntimeError)

class ImporterController < ApplicationController
  using RedmineImporter::Patches::Redmine51ToFsMethodPatch
  before_action :find_project
  # Every action requires the :import permission on the URL's project (the
  # importer module must be enabled there and the role must allow it), like
  # Redmine core's project-scoped controllers.
  before_action :authorize

  ISSUE_ATTRS = %i[id subject assigned_to fixed_version
                   author description category priority tracker status
                   start_date due_date done_ratio estimated_hours
                   parent_issue watchers is_private].freeze

  # Wall-clock budget of a single run request. Together with
  # max_items_per_request this mirrors Redmine core's ImportsController#run,
  # which processes at most 5 items / 10 seconds per request and lets the
  # client drive the rest through repeated requests.
  MAX_TIME_PER_REQUEST = 10.seconds

  def index; end

  def match
    if params[:file].blank?
      flash[:error] = I18n.t(:flash_csv_file_is_blank)
      redirect_to action: :index
      return
    end

    # Delete existing iip to ensure there can't be two iips for a user
    # within the same project; imports the user has in progress on other
    # projects are independent and must not be discarded
    ImportInProgress.where(user_id: User.current.id, project_id: @project.id).delete_all
    # save import-in-progress data, keyed by user and originating project;
    # run/result requests for any other project must not see or resume it
    iip = ImportInProgress.find_or_create_by(user_id: User.current.id, project_id: @project.id)
    iip.quote_char = params[:wrapper]
    iip.col_sep = params[:splitter]
    iip.encoding = params[:encoding]
    iip.created = Time.new
    if params[:file].present?
      raw_data = params[:file].read

      validate_encoding_mismatch(raw_data, params[:encoding])
      return if flash[:error].present?
      iip.csv_data = raw_data
    end
    iip.save

    # Put the timestamp in the params to detect
    # users with two imports in progress
    @import_timestamp = iip.created.strftime('%Y-%m-%d %H:%M:%S')
    @original_filename = params[:file].original_filename

    flash.delete(:error)
    validate_csv_data(iip.csv_data)
    return if flash[:error].present?

    # Check CSV row count limit
    validate_csv_row_limit(iip)
    return if flash[:error].present?

    sample_data(iip)
    return if flash[:error].present?

    set_csv_headers(iip)
    return if flash[:error].present?

    # fields
    @attrs = []
    ISSUE_ATTRS.each do |attr|
      # @attrs.push([l_has_string?("field_#{attr}".to_sym) ? l("field_#{attr}".to_sym) : attr.to_s.humanize, attr])
      @attrs.push([l_or_humanize(attr, prefix: 'field_'), "standard_field-#{attr}"])
    end
    @project.all_issue_custom_fields.each do |cfield|
      @attrs.push([cfield.name, "custom_field-#{cfield.name}"])
    end
    IssueRelation::TYPES.each_pair do |rtype, rinfo|
      @attrs.push([l_or_humanize(rinfo[:name]), "issue_relation-#{rtype}"])
    end
    @attrs.sort!
  end

  # POST: validates the submitted mapping, persists it on the
  # ImportInProgress record and redirects to the run page; the rows are then
  # imported in batches driven by POST run requests.
  # GET: renders the report of a finished import from the persisted state.
  def result
    if request.post?
      prepare_import
    else
      show_result
    end
  end

  # GET: progress page. POST: imports one batch and responds with a redirect
  # (html) or a self-recursive ajax snippet (js) until every row is consumed.
  def run
    if request.post?
      process_batch
    else
      show_run_page
    end
  end

  def translate_unique_attr(issue, unique_field, unique_attr, unique_attr_checked)
    # translate unique_attr if it's a custom field -- only on the first issue
    unless unique_attr_checked
      if unique_field && !ISSUE_ATTRS.include?(unique_attr.to_sym)
        # fields_map values carry a 'custom_field-' prefix (see #match)
        cf_name = unique_attr.delete_prefix('custom_field-')
        issue.available_custom_fields.each do |cf|
          if cf.name == cf_name
            unique_attr = "cf_#{cf.id}"
            break
          end
        end
      end
      unique_attr_checked = true
    end
    unique_attr
  end

  def handle_issue_update(issue, row, author, status, update_other_project, journal_field, unique_attr, unique_field, ignore_non_exist, update_issue)
    if update_issue
      begin
        issue = issue_for_unique_attr(unique_attr, row[unique_field], row)

        # ignore other project's issue or not
        if issue.project_id != @project.id && !update_other_project
          @skip_count += 1
          raise RowFailed
        end

        # ignore closed issue except reopen
        if issue.status.is_closed?
          if status.nil? || status.is_closed?
            @skip_count += 1
            raise RowFailed
          end
        end

        # An issue the user cannot edit in the Redmine UI cannot be changed by import either
        # (nothing is saved, so the row counts as skipped)
        unless issue.attributes_editable?(User.current)
          @skip_count += 1
          raise RowFailed
        end
        # Whether the tracker is read-only is judged on the state before the change
        @tracker_read_only = issue.read_only_attribute_names.include?('tracker_id')

        # init journal
        note = row[journal_field] || ''
        journal = issue.init_journal(author || User.current,
                                     note || '')
        journal.notify = false # disable journal's notification to use custom one down below
        @update_count += 1
      rescue NoIssueForUniqueValue
        if ignore_non_exist
          @skip_count += 1
          raise RowFailed
        else
          log_failure(row,
                      l(:warning_no_match_for_update, issue_num: @failed_count + 1,
                                                      value: row[unique_field]))
          raise RowFailed
        end
      rescue MultipleIssuesForUniqueValue
        log_failure(row,
                    l(:warning_multiple_matches_for_update, issue_num: @failed_count + 1,
                                                            value: row[unique_field]))
        raise RowFailed
      rescue UnsupportedUniqueField
        log_failure(row, l(:warning_unique_field_not_supported, attr: unique_field))
        raise RowFailed
      end
    end
    [issue, journal]
  end

  def update_project_issues_stat(project)
    if @affect_projects_issues.key?(project.name)
      @affect_projects_issues[project.name] += 1
    else
      @affect_projects_issues[project.name] = 1
    end
  end

  def assign_issue_attrs(issue, category, fixed_version_id, assigned_to, status, row, priority, tracker)
    # required attributes
    if assignable?(:status)
      issue.status_id = !status.nil? ? status.id : issue.status_id
    end
    if assignable?(:priority)
      issue.priority_id = !priority.nil? ? priority.id : issue.priority_id
    end
    if assignable?(:subject)
      issue.subject = fetch('standard_field-subject', row) || issue.subject
    end
    if assignable?(:tracker)
      issue.tracker_id = tracker.present? ? tracker.id : issue.tracker_id
    end

    # optional attributes
    issue.description = fetch('standard_field-description', row) if assignable?(:description)
    issue.category_id = category.try(:id) if assignable?(:category)

    %w[start_date due_date].each do |date_field_name|
      next unless assignable?(date_field_name)

      date_field_value = fetch("standard_field-#{date_field_name}", row)

      if date_field_value.present?
        begin
          issue.send("#{date_field_name}=", Date.parse(date_field_value))
        rescue ArgumentError
          @error_value = date_field_value
          raise ArgumentError
        end
      else
        issue.send("#{date_field_name}=", nil)
      end
    end

    if assignable?(:assigned_to)
      issue.assigned_to_id = assigned_to.try(:id)
      unless issue.assigned_to.in?(issue.assignable_users)
        issue.assigned_to = nil
      end
    end
    issue.fixed_version_id = fixed_version_id if assignable?(:fixed_version)
    issue.done_ratio = fetch('standard_field-done_ratio', row) if assignable?(:done_ratio)
    if assignable?(:estimated_hours)
      issue.estimated_hours = fetch('standard_field-estimated_hours', row)
    end
    if assignable?(:is_private)
      issue.is_private = (convert_to_boolean(fetch('standard_field-is_private', row)) || false)
    end
  end

  def assignable?(field)
    raise unless ISSUE_ATTRS.include?(field.to_sym)

    @attrs_map.key?("standard_field-#{field}")
  end

  def handle_parent_issues(issue, row, ignore_non_exist, unique_attr, unique_field)
    return unless assignable?(:parent_issue)

    parent_value = fetch('standard_field-parent_issue', row)
    return unless parent_value.present?

    # When unique_attr is 'standard_field-id' and use_issue_id is false,
    # the # column is used only for CSV-internal references.
    # Use cache-based lookup to support deferred reference resolution.
    if unique_attr == 'standard_field-id' && !use_issue_id
      if cached_parent = @issue_by_unique_attr[parent_value]
        issue.parent_issue_id = cached_parent.id
        return false
      end

      # Parent not in cache yet - register callback for deferred assignment
      @deferred_callbacks.register(parent_value, :set_parent, row[unique_field])
      return parent_value.to_s.delete_prefix('#') != issue.parent_id.to_s
    end
    # As in Redmine core, specifying the current parent counts as unchanged even if it is no longer visible
    return false if unique_attr == 'standard_field-id' && parent_value.to_s.delete_prefix('#') == issue.parent_id.to_s

    # Standard lookup via issue_for_unique_attr
    issue.parent_issue_id = issue_for_unique_attr(unique_attr, parent_value, row).id
    false
  rescue NoIssueForUniqueValue
    # Register callback for deferred parent assignment
    # Parent issue may appear later in CSV
    @deferred_callbacks.register(parent_value, :set_parent, row[unique_field])
    true
  rescue MultipleIssuesForUniqueValue
    @failed_count += 1
    @failed_issues[@failed_count] = row
    @messages << l(:warning_parent_multiple_matches, issue_num: @failed_count, value: parent_value)
    raise RowFailed
  rescue UnsupportedUniqueField
    log_failure(row, l(:warning_unique_field_not_supported, attr: unique_field))
    raise RowFailed
  end

  def handle_watchers(issue, row, watchers)
    return unless assignable?(:watchers)

    watcher_failed_count = 0
    if watchers
      watchers.split(',').each do |watcher|
        begin
          watcher_user = user_for_login!(watcher)
          next if issue.watcher_users.include?(watcher_user)

          if issue.valid_watcher?(watcher_user)
            issue.add_watcher(watcher_user)
          end
        rescue ActiveRecord::RecordNotFound
          if watcher_failed_count == 0
            @failed_count += 1
            @failed_issues[@failed_count] = row
          end
          watcher_failed_count += 1
          @messages << l(:warning_watcher_not_found, issue_num: @failed_count, login: watcher)
        end
      end
    end
    raise RowFailed if watcher_failed_count > 0
  end

  def handle_custom_fields(add_versions, issue, project, row)
    custom_failed_count = 0
    issue.custom_field_values = issue.available_custom_fields.each_with_object({}) do |cf, h|
      next h unless @attrs_map.key?("custom_field-#{cf.name}") # this cf is absent or ignored.

      value = row[@attrs_map["custom_field-#{cf.name}"]]
      if cf.multiple
        h[cf.id] = process_multivalue_custom_field(project, add_versions, issue, cf, value)
      else
        begin
          if value.present?
            value = case cf.field_format
                    when 'user'
                      user = user_id_for_login!(value)
                      if user.in?(cf.format.possible_values_records(cf, issue).map(&:id))
                        user == User.anonymous.id ? nil : user.to_s
                      end
                    when 'version'
                      version_id_for_name!(project, value, add_versions).to_s
                    when 'date'
                      value.to_date.to_fs(:db)
                    when 'bool'
                      convert_to_0_or_1(value)
                    when 'enumeration'
                      enumeration_id_for_name!(cf, value).to_s
                    else
                      value
                    end
          else
            value = nil
          end

          h[cf.id] = value
        rescue StandardError
          if custom_failed_count == 0
            custom_failed_count += 1
            @failed_count += 1
            @failed_issues[@failed_count] = row
          end
          @messages << l(:warning_custom_field_invalid, field_name: cf.name,
                                                            issue_num: @failed_count, value: value)
        end
      end
    end
    raise RowFailed if custom_failed_count > 0
  end

  private

  # As in Redmine core, non-editable custom fields are never rewritten,
  # not even for a format difference or a blank hidden column
  def keep_locked_custom_field_values(issue)
    editable_ids = issue.editable_custom_field_values.map(&:custom_field_id)
    issue.custom_field_values.each { |v| v.value = v.value_was unless editable_ids.include?(v.custom_field_id) }
  end

  # Does the row change a workflow read-only field, a hidden custom field or the status to a disallowed one?
  # Same rules as core safe_attributes=: tracker judged before the change, status only when given in a column.
  # Any non-blank hidden cell is a violation so values cannot be guessed; 1.50 vs 1.5 is not a change
  def workflow_violation?(issue, row, status, deferred_parent)
    user = User.current
    read_only = issue.read_only_attribute_names
    numeric = %w[int float]
    values = lambda do |cfv, v|
      cf = cfv.custom_field
      Array(v).compact_blank.map { |x| numeric.include?(cf.field_format) ? cf.cast_value(x) : x.to_s }.sort
    end
    changed = issue.changes.reject { |_, (was, now)| was.blank? && now.blank? }.keys - ['tracker_id']
    # parent_issue_id is virtual and not in changes; a parent pointing to a later CSV row
    # is set after save, so count it as a change here
    changed += ['parent_issue_id'] if deferred_parent || issue.parent_issue_id.to_s != issue.parent_id.to_s
    visible_cf_ids = issue.visible_custom_field_values(user).map(&:custom_field_id)
    hidden_cell = issue.custom_field_values.any? do |v|
      column = @attrs_map["custom_field-#{v.custom_field.name}"]
      visible_cf_ids.exclude?(v.custom_field_id) && column && row[column].present?
    end
    changed_cf_ids = issue.custom_field_values.reject { |v| values.call(v, v.value) == values.call(v, v.value_was) }
                          .map(&:custom_field_id)

    (changed & read_only).any? ||
      (@tracker_read_only && issue.tracker_id_changed?) ||
      hidden_cell ||
      changed_cf_ids.any? { |id| visible_cf_ids.include?(id) && read_only.include?(id.to_s) } ||
      (status && issue.status_id_changed? && issue.new_statuses_allowed_to(user).exclude?(issue.status))
  end

  # POST result: everything the legacy single-request import did before its
  # row loop — validations plus persisting the mapping so subsequent run
  # requests can restore it.
  def prepare_import
    # used for bookkeeping
    flash.delete(:error)

    init_display_state

    # Retrieve saved import data
    iip = current_import_in_progress
    if iip.nil?
      flash[:error] = l(:error_no_import_in_progress)
      return
    end
    if iip.created.strftime('%Y-%m-%d %H:%M:%S') != params[:import_timestamp]
      flash[:error] = l(:error_import_superseded)
      return
    end
    # A mapping form may only be submitted once per uploaded file (the legacy
    # implementation guaranteed this by deleting the iip after importing);
    # re-submitting would restart the import and duplicate issues. The
    # timestamp matched above, so this is the form of the import the user
    # already started (typically the browser's back button from the progress
    # page): send them back to that import instead of failing with the
    # misleading "superseded" error — to the progress page while it is
    # running, so polling resumes from the saved position, or to its report
    # once it finished.
    if iip.settings.present?
      if iip.finished?
        flash[:notice] = l(:notice_import_already_finished)
        redirect_to project_importer_result_path(project_id: @project)
      else
        flash[:notice] = l(:notice_import_already_running)
        redirect_to project_importer_run_path(project_id: @project)
      end
      return
    end

    @import_params = extract_import_params
    fields_map = @import_params['fields_map']
    unique_field = @import_params['unique_field']
    unique_attr = fields_map[unique_field]

    # attrs_map is fields_map's invert
    @attrs_map = fields_map.invert

    # validation!
    # if the unique_attr is blank but any of the following opts is turned on,
    if unique_attr.blank?
      if @import_params['update_issue']
        flash[:error] = l(:text_rmi_specify_unique_field_for_update)
      elsif @attrs_map['standard_field-parent_issue'].present?
        flash[:error] = l(:text_rmi_specify_unique_field_for_column,
                          column: l(:field_parent_issue))
      else IssueRelation::TYPES.each_key.any? { |t| @attrs_map["issue_relation-#{t}"].present? }
           IssueRelation::TYPES.each_key do |t|
             if @attrs_map["issue_relation-#{t}"].present?
               flash[:error] = l(:text_rmi_specify_unique_field_for_column,
                                 column: l("label_#{t}".to_sym))
             end
           end
      end
    end

    # validate that the id attribute has been selected
    if use_issue_id
      if @attrs_map['standard_field-id'].blank?
        flash[:error] = l(:error_must_map_id_column)
      end
    end

    # if error is full, NOP (renders the result template with the flash)
    return if flash[:error].present?

    total_items, headers = count_csv_rows(iip)

    iip.import_settings = {
      'params' => @import_params,
      'headers' => headers,
      'counts' => { 'handle_count' => 0, 'update_count' => 0,
                    'skip_count' => 0, 'failed_count' => 0 },
      'messages' => [],
      'affect_projects_issues' => {},
      'failed_rows' => [],
      'issue_ids' => {},
      'callbacks' => {}
    }
    iip.total_items = total_items
    iip.position = 0
    iip.finished = false
    iip.save!

    redirect_to project_importer_run_path(project_id: @project)
  end

  # GET run
  def show_run_page
    @iip = current_import_in_progress
    if @iip.nil? || @iip.settings.blank?
      flash[:error] = l(:error_no_import_in_progress)
      redirect_to project_importer_path(project_id: @project)
    elsif @iip.finished?
      redirect_to project_importer_result_path(project_id: @project)
    end
  end

  # POST run
  def process_batch
    @iip = current_import_in_progress
    if @iip.nil? || @iip.settings.blank?
      flash[:error] = l(:error_no_import_in_progress)
      return redirect_to project_importer_path(project_id: @project)
    end
    # Serialize concurrent run requests (a reloaded progress page or a second
    # tab starts another polling chain): the row lock blocks the concurrent
    # request until this batch commits, so it re-reads the advanced position
    # and continues with the following rows instead of re-importing the same
    # ones. The lock's transaction also makes the batch atomic — when a row
    # fails with an unexpected error the whole batch rolls back, so a retry
    # never duplicates issues.
    @iip.with_lock do
      unless @iip.finished?
        restore_import_state(@iip)
        interrupted = run_batch(@iip)

        unless interrupted
          # Warn about any unresolved deferred references
          @deferred_callbacks.warn_unresolved

          if use_issue_id && ActiveRecord::Base.connection.respond_to?(:reset_pk_sequence!)
            ActiveRecord::Base.connection.reset_pk_sequence!(Issue.table_name)
          end

          # Garbage prevention: clean up imports abandoned for more than
          # 3 days — only when an import finishes (not on the hot polling
          # path), and never the import that just finished
          ImportInProgress.where('created < ?', Time.new - 3 * 24 * 60 * 60)
                          .where.not(id: @iip.id).delete_all
        end

        persist_import_state(@iip, finished: !interrupted)
      end
    end

    respond_after_batch
  end

  def respond_after_batch
    respond_to do |format|
      format.html do
        if @iip.finished?
          redirect_to project_importer_result_path(project_id: @project)
        else
          redirect_to project_importer_run_path(project_id: @project)
        end
      end
      format.js # run.js.erb updates the progress bar and re-posts itself
    end
  end

  # GET result
  def show_result
    init_display_state

    iip = current_import_in_progress
    if iip.nil? || iip.settings.blank?
      flash.now[:error] = l(:error_no_import_in_progress)
      return
    end
    return redirect_to project_importer_run_path(project_id: @project) unless iip.finished?

    settings = iip.import_settings
    counts = settings['counts'] || {}
    @handle_count = counts['handle_count'].to_i
    @update_count = counts['update_count'].to_i
    @skip_count = counts['skip_count'].to_i
    @failed_count = counts['failed_count'].to_i
    @messages = settings['messages'] || []
    @affect_projects_issues = settings['affect_projects_issues'] || {}
    @headers = settings['headers'] || []
    @failed_issues = (settings['failed_rows'] || [])
                     .map { |index, fields| [index.to_i, CSV::Row.new(@headers, fields)] }
                     .sort_by(&:first)
  end

  # Imports rows until the batch budget (max_items_per_request rows or
  # MAX_TIME_PER_REQUEST) runs out. The CSV is re-parsed from the top on
  # every request and rows up to iip.position are skipped, mirroring
  # Redmine core's Import#run. Returns true when interrupted mid-file.
  def run_batch(iip)
    csv_opt = { headers: true,
                encoding: 'UTF-8',
                quote_char: iip.quote_char,
                col_sep: iip.col_sep }
    resume_after = iip.position
    imported = 0
    started_on = Time.now
    interrupted = false
    position = 0

    CSV.new(iip.csv_data, **csv_opt).each do |row|
      position += 1
      next if position <= resume_after

      if imported >= max_items_per_request || Time.now >= started_on + MAX_TIME_PER_REQUEST
        interrupted = true
        break
      end

      import_row(row)
      imported += 1
      iip.position = position
    end

    interrupted
  end

  # One row of the legacy import loop, unchanged apart from reading the
  # import options from the persisted settings and returning (instead of
  # `next`) when the row fails.
  def import_row(row)
    update_issue = import_param('update_issue')
    update_other_project = import_param('update_other_project')
    send_emails = import_param('send_emails')
    add_categories = import_param('add_categories')
    add_versions = import_param('add_versions')
    ignore_non_exist = import_param('ignore_non_exist')
    unique_field = import_param('unique_field')
    default_tracker = import_param('default_tracker')
    journal_field = import_param('journal_field')

    @deferred_callbacks.begin_row
    project = Project.find_by_name(fetch('standard_field-project', row))
    project ||= @project

    begin
      # A project column must not reach a project the user cannot act in: creating needs add_issues there,
      # updating needs an edit permission (categories and versions may be created there before the issue check)
      permissions = update_issue ? [:edit_issues, :edit_own_issues] : [:add_issues]
      if project != @project && permissions.none? { |permission| User.current.allowed_to?(permission, project) }
        @unfound_class = 'Project'
        @unfound_key = fetch('standard_field-project', row)
        raise ActiveRecord::RecordNotFound
      end

      row.each do |k, v|
        k = k.unpack('U*').pack('U*') if k.is_a?(String)
        v = v.unpack('U*').pack('U*') if v.is_a?(String)

        row[k] = v
      end

      issue = Issue.new
      issue.notify = false

      issue.id = fetch('standard_field-id', row) if use_issue_id

      tracker = Tracker.find_by_name(fetch('standard_field-tracker', row))
      status = IssueStatus.find_by_name(fetch('standard_field-status', row))
      author = if @attrs_map.key?('standard_field-author') && @attrs_map['standard_field-author']
                 user_for_login!(fetch('standard_field-author', row))
               else
                 User.current
               end
      # As in Redmine core (author_id is not a safe attribute), only admins may act as another user
      unless author == User.current || User.current.admin?
        log_failure(row, l(:warning_author_not_allowed, issue_num: @failed_count + 1,
                                                        login: fetch('standard_field-author', row)))
        return
      end
      priority = Enumeration.find_by_name(fetch('standard_field-priority', row))
      category_name = fetch('standard_field-category', row)
      category = IssueCategory.find_by_project_id_and_name(project.id,
                                                           category_name)

      if !category \
        && category_name && !category_name.empty? \
        && add_categories

        category = project.issue_categories.build(name: category_name)
        category.save
      end

      if category.blank? && fetch('standard_field-category', row).present?
        @unfound_class = 'Category'
        @unfound_key = fetch('standard_field-category', row)
        raise ActiveRecord::RecordNotFound
      end

      if fetch('standard_field-assigned_to', row).present?
        assigned_to = user_for_login!(fetch('standard_field-assigned_to', row))
        assigned_to = nil if assigned_to == User.anonymous
      else
        assigned_to = nil
      end

      if fetch('standard_field-fixed_version', row).present?
        fixed_version_name = fetch('standard_field-fixed_version', row)
        fixed_version_id = version_id_for_name!(project,
                                                fixed_version_name,
                                                add_versions)
      else
        fixed_version_name = nil
        fixed_version_id = nil
      end

      watchers = fetch('standard_field-watchers', row)

      issue.project_id = !project.nil? ? project.id : @project.id
      issue.tracker_id = !tracker.nil? ? tracker.id : default_tracker
      issue.author_id = !author.nil? ? author.id : User.current.id
    rescue ActiveRecord::RecordNotFound
      log_failure(row, l(:warning_record_not_found, issue_num: @failed_count + 1,
                                                            class_name: @unfound_class, key: @unfound_key))
      return
    end

    begin
      @unique_attr = translate_unique_attr(issue, unique_field, @unique_attr, @unique_attr_checked)
      @unique_attr_checked = true

      issue, journal = handle_issue_update(issue, row, author, status, update_other_project, journal_field,
                                           @unique_attr, unique_field, ignore_non_exist, update_issue)

      project ||= Project.find_by_id(issue.project_id)

      update_project_issues_stat(project)
      assign_issue_attrs(issue, category, fixed_version_id, assigned_to, status, row, priority, tracker)
      deferred_parent = handle_parent_issues(issue, row, ignore_non_exist, @unique_attr, unique_field)
      handle_custom_fields(add_versions, issue, project, row)
      issue.singleton_class.include RedmineImporter::Concerns::ValidateStatus
      # Skip violating rows entirely (handle_issue_update has already counted them); a row that is also invalid
      # is reported as a validation error without saving. Watchers are saved immediately, so they are not added
      violation = update_issue && workflow_violation?(issue, row, status, deferred_parent)
      if violation && issue.valid?
        @update_count -= 1
        @skip_count += 1
        @affect_projects_issues[project.name] -= 1
        @affect_projects_issues.delete(project.name) if @affect_projects_issues[project.name].zero?
        return
      end

      handle_watchers(issue, row, watchers) unless violation
      keep_locked_custom_field_values(issue) if update_issue && !violation
    rescue RowFailed
      return
    rescue ActiveRecord::RecordNotFound
      log_failure(row, l(:warning_record_not_found, issue_num: @failed_count + 1,
                                                    class_name: @unfound_class, key: @unfound_key))
      return
    rescue ArgumentError
      log_failure(row, l(:warning_invalid_value, issue_num: @failed_count + 1, value: @error_value))
      return
    end

    begin
      # The savepoint keeps the surrounding batch transaction usable when the
      # INSERT itself fails (e.g. on the primary key with use_issue_id) —
      # PostgreSQL aborts the whole transaction on any SQL error otherwise.
      issue_saved = !violation && Issue.transaction(requires_new: true) { issue.save }
    rescue ActiveRecord::RecordNotUnique
      issue_saved = false
      @messages << l(:error_issue_id_taken)
    end

    if issue_saved
      @issue_by_unique_attr[row[unique_field]] = issue if unique_field
      @deferred_callbacks.execute(row[unique_field], issue) if unique_field

      if send_emails
        if update_issue
          if Setting.notified_events.include?('issue_updated') \
             && !(issue.current_journal.details.empty? && issue.current_journal.notes.blank?)

            Mailer.deliver_issue_edit(issue.current_journal)
          end
        else
          if Setting.notified_events.include?('issue_added')
            Mailer.deliver_issue_add(issue)
          end
        end
      end

      # Issue relations
      IssueRelation::TYPES.each_pair do |rtype, _rinfo|
        other_value = row[@attrs_map["issue_relation-#{rtype}"]]
        next if other_value.blank?

        begin
          # When unique_attr is 'standard_field-id' and use_issue_id is false,
          # use cache-based lookup to support deferred reference resolution.
          if @unique_attr == 'standard_field-id' && !use_issue_id
            other_issue = @issue_by_unique_attr[other_value]
            unless other_issue
              # Target not in cache yet - register callback for deferred creation
              @deferred_callbacks.register(other_value, :add_relation, row[unique_field], rtype)
              next
            end
          else
            other_issue = issue_for_unique_attr(@unique_attr, other_value, row)
          end

          already_related = issue.relations.any? do |r|
            (r.other_issue(issue).id == other_issue.id) \
              && (r.relation_type_for(issue) == rtype)
          end
          next if already_related

          relation = IssueRelation.new(issue_from: issue,
                                       issue_to: other_issue,
                                       relation_type: rtype)
          unless relation.save
            @messages << "Warning: Failed to create relation: #{relation.errors.full_messages.join(', ')}"
          end
        rescue NoIssueForUniqueValue
          # Register callback for deferred relation creation
          # Target issue may appear later in CSV
          @deferred_callbacks.register(other_value, :add_relation, row[unique_field], rtype)
        rescue MultipleIssuesForUniqueValue
          @messages << "Warning: Multiple matches for relation target '#{other_value}'"
        rescue UnsupportedUniqueField
          @messages << l(:warning_unique_field_not_supported, attr: unique_field)
        end
      end

      journal

      @handle_count += 1

    else
      @failed_count += 1
      @failed_issues[@failed_count] = row
      @messages << l(:warning_validation_errors, issue_num: @failed_count)
      issue.errors.each do |attr, error_message|
        @messages << l(:warning_attr_error, attr: attr, message: error_message)
      end
    end
  ensure
    # Do not carry changes from an unsaved row over to the next row for the same issue
    @issue_by_unique_attr.forget(row[unique_field]) if unique_field && !issue_saved
    @deferred_callbacks.discard_row unless issue_saved
  end

  # Import options captured from the mapping form, in a JSON-serializable
  # shape so run requests can restore them from the ImportInProgress record.
  def extract_import_params
    fields_map = {}
    params[:fields_map].each { |k, v| fields_map[k.unpack('U*').pack('U*')] = v }

    {
      'fields_map' => fields_map,
      'unique_field' => params[:unique_field].present? ? params[:unique_field] : nil,
      'update_issue' => params[:update_issue],
      'update_other_project' => params[:update_other_project],
      'send_emails' => params[:send_emails],
      'add_categories' => params[:add_categories],
      'add_versions' => params[:add_versions],
      'ignore_non_exist' => params[:ignore_non_exist],
      'use_anonymous' => params[:use_anonymous],
      'use_issue_id' => params[:use_issue_id],
      'default_tracker' => params[:default_tracker],
      'journal_field' => params[:journal_field]
    }
  end

  def import_param(key)
    (@import_params || {})[key]
  end

  def restore_import_state(iip)
    settings = iip.import_settings
    @import_params = settings['params'] || {}
    fields_map = @import_params['fields_map'] || {}
    @attrs_map = fields_map.invert
    @unique_attr = fields_map[@import_params['unique_field']]
    @unique_attr_checked = false

    counts = settings['counts'] || {}
    @handle_count = counts['handle_count'].to_i
    @update_count = counts['update_count'].to_i
    @skip_count = counts['skip_count'].to_i
    @failed_count = counts['failed_count'].to_i
    @messages = settings['messages'] || []
    @affect_projects_issues = settings['affect_projects_issues'] || {}
    @csv_headers = settings['headers'] || []
    @failed_issues = (settings['failed_rows'] || []).each_with_object({}) do |(index, fields), h|
      h[index.to_i] = CSV::Row.new(@csv_headers, fields)
    end

    # This is a cache of previously inserted issues indexed by the value
    # the user provided in the unique column
    @issue_by_unique_attr = RedmineImporter::IssueUniqueCache.new(settings['issue_ids'])
    # Cache of user id by login
    @user_by_login = {}
    # Cache of Version by name
    @version_id_by_name = {}
    # Cache of CustomFieldEnumeration by name
    @enumeration_id_by_name = {}
    # Deferred callbacks for resolving forward references in CSV
    @deferred_callbacks = RedmineImporter::DeferredCallbacks.new(
      issue_cache: @issue_by_unique_attr,
      messages: @messages,
      pending: settings['callbacks'] || {},
      workflow_user: (User.current if import_param('update_issue'))
    )
  end

  def persist_import_state(iip, finished:)
    settings = iip.import_settings
    settings['counts'] = { 'handle_count' => @handle_count,
                           'update_count' => @update_count,
                           'skip_count' => @skip_count,
                           'failed_count' => @failed_count }
    settings['messages'] = @messages
    settings['affect_projects_issues'] = @affect_projects_issues
    settings['failed_rows'] = @failed_issues.map { |index, row| [index, row.fields] }
    settings['issue_ids'] = @issue_by_unique_attr.ids
    settings['callbacks'] = @deferred_callbacks.pending
    iip.import_settings = settings
    iip.finished = finished
    iip.save!
  end

  def init_display_state
    @handle_count = 0
    @update_count = 0
    @skip_count = 0
    @failed_count = 0
    @failed_issues = {}
    @messages = []
    @affect_projects_issues = {}
    @headers = []
  end

  def count_csv_rows(iip)
    count = 0
    headers = []
    CSV.new(iip.csv_data, headers: true,
                          encoding: 'UTF-8',
                          quote_char: iip.quote_char,
                          col_sep: iip.col_sep).each do |row|
      headers = row.headers if count.zero?
      count += 1
    end
    [count, headers]
  end

  # Rows imported per run request. Kept as a method (not a constant) so
  # tests can stub it, like Redmine core's ImportsController.
  def max_items_per_request
    5
  end

  def use_issue_id
    import_param('use_issue_id').present?
  end

  def fetch(key, row)
    row[@attrs_map[key]]
  end

  def log_failure(row, msg)
    @failed_count += 1
    @failed_issues[@failed_count] = row
    @messages << msg
  end

  def find_project
    @project = Project.find(params[:project_id])
  end

  # The import the current user started on the current project. Scoping by
  # project (in addition to user) makes an import invisible from any other
  # project's URL: the batch target project is derived from the URL, so a
  # stale tab on a foreign project would otherwise import the remaining rows
  # into that unrelated project. A mismatch behaves exactly like
  # "no import in progress".
  def current_import_in_progress
    ImportInProgress.find_by(user_id: User.current.id, project_id: @project.id)
  end

  def flash_message(type, text)
    flash[type] ||= ''
    flash[type] += "#{text}<br/>"
  end

  def validate_encoding_mismatch(raw_data, encoding)
    return if encoding == 'N'  # NKF auto-detect, skip validation

    source_encoding = { 'U' => 'UTF-8', 'S' => 'Shift_JIS', 'EUC' => 'EUC-JP' }[encoding]
    return if source_encoding.nil?

    unless raw_data.dup.force_encoding(source_encoding).valid_encoding?
      flash[:error] = l(:error_encoding_mismatch)
      redirect_to project_importer_path(project_id: @project)
    end
  end

  def validate_csv_data(csv_data)
    if csv_data.lines.to_a.size <= 1
      flash[:error] = l(:error_csv_no_data) +
        '<br/><br/>Header :<br/>'.html_safe + csv_data.encode('UTF-8', invalid: :replace, undef: :replace)

      redirect_to project_importer_path(project_id: @project)

      nil
    end
  end

  def validate_csv_row_limit(iip)
    max_rows = Setting.plugin_redmine_importer['max_csv_rows'].to_i
    max_rows = 5000 if max_rows <= 0 # Default fallback

    # Count actual data rows using CSV parser (excluding header)
    row_count = 0
    begin
      CSV.new(iip.csv_data, headers: true,
                           encoding: 'UTF-8',
                           quote_char: iip.quote_char,
                           col_sep: iip.col_sep).each do
        row_count += 1
      end
    rescue StandardError => e
      # If CSV parsing fails, fall back to line counting
      row_count = iip.csv_data.lines.to_a.size - 1
    end

    if row_count > max_rows
      flash[:error] = I18n.t(:error_csv_row_limit_exceeded,
                            max_rows: max_rows,
                            actual_rows: row_count)
      redirect_to project_importer_path(project_id: @project)
    end
  end

  def sample_data(iip)
    # display sample
    sample_count = 5
    @samples = []

    begin
      CSV.new(iip.csv_data, headers: true,
                            encoding: 'UTF-8',
                            quote_char: iip.quote_char,
                            col_sep: iip.col_sep).each_with_index do |row, i|
        @samples[i] = row
        break if i >= sample_count
      end # do
    rescue Exception => e
      csv_data_lines = iip.csv_data.lines.to_a

      error_message = e.message +
                      '<br/><br/>Header :<br/>'.html_safe +
                      csv_data_lines[0].to_s.encode('UTF-8', invalid: :replace, undef: :replace)

      # if there was an exception, probably happened on line after the last sampled.
      unless csv_data_lines.empty?
        error_message += '<br/><br/>Error on header or line :<br/>'.html_safe +
                         csv_data_lines[@samples.size + 1].to_s.encode('UTF-8', invalid: :replace, undef: :replace)
      end

      flash[:error] = error_message

      redirect_to project_importer_path(project_id: @project)

      nil
    end
  end

  def set_csv_headers(iip)
    @headers = @samples[0].headers unless @samples.empty?

    missing_header_columns = ''
    @headers.each_with_index do |h, i|
      missing_header_columns += " #{i + 1}" if h.nil?
    end

    if missing_header_columns.present?
      flash[:error] = l(:error_csv_missing_headers, columns: missing_header_columns, total: @headers.size) +
        '<br/><br/>Header :<br/>'.html_safe + iip.csv_data.lines.to_a[0].to_s.encode('UTF-8', invalid: :replace, undef: :replace)

      redirect_to project_importer_path(project_id: @project)

      nil
    end
  end

  # Returns the issue object associated with the given value of the given attribute.
  # Raises NoIssueForUniqueValue if not found or MultipleIssuesForUniqueValue
  def issue_for_unique_attr(unique_attr, attr_value, row_data)
    if @issue_by_unique_attr.key?(attr_value)
      cached = @issue_by_unique_attr[attr_value]
      # The cache is authoritative for values this import created: a nil hit (deleted after an earlier batch)
      # or an issue an earlier row made invisible is treated as not found, like Issue.visible below
      return cached if cached&.visible?

      raise NoIssueForUniqueValue, "Issue with #{unique_attr} of '#{attr_value}' was deleted or is not visible"
    end

    if use_issue_id && unique_attr == 'standard_field-id'
      # Treat an invisible issue like a missing one so its existence is not leaked
      issues = [Issue.visible.find_by_id(attr_value)].compact
    else
      # Use IssueQuery class Redmine >= 2.3.0
      begin
        if Module.const_get('IssueQuery') && IssueQuery.is_a?(Class)
          query_class = IssueQuery
        end
      rescue NameError
        query_class = Query
      end

      query = query_class.new(name: '_importer', project: @project)
      query.add_filter('status_id', '*', [1])
      # add_filter silently ignores invalid filter names (returning nil), which
      # would turn the query into an unfiltered "all issues" search
      if query.add_filter(query_filter_for_unique_attr(unique_attr), '=', [attr_value]).nil?
        raise UnsupportedUniqueField, "'#{unique_attr}' is not a valid IssueQuery filter"
      end

      issues = Issue.visible.joins([:project])
                    .includes(%i[assigned_to status tracker project priority
                                 category fixed_version])
                    .limit(2)
                    .where(query.statement)
    end

    if issues.size > 1
      @failed_count += 1
      @failed_issues[@failed_count] = row_data
      @messages << l(:warning_duplicate_unique_value, attr: unique_attr, value: attr_value,
                                                        issue_num: @failed_count)
      raise MultipleIssuesForUniqueValue, "Unique field #{unique_attr} with" \
        " value '#{attr_value}' has duplicate record"
    elsif issues.empty? || issues[0].nil?
      raise NoIssueForUniqueValue, "No issue with #{unique_attr} of '#{attr_value}' found"
    else
      issues.first
    end
  end

  # Maps a unique_attr from fields_map to a valid IssueQuery filter name.
  # Custom fields are already translated to 'cf_<id>' by translate_unique_attr.
  # Other standard fields (tracker, priority, ...) would require translating
  # names to ids, so they are left as-is and rejected by the add_filter guard.
  def query_filter_for_unique_attr(unique_attr)
    case unique_attr
    when 'standard_field-id' then 'issue_id'
    when 'standard_field-subject' then 'subject'
    else unique_attr
    end
  end

  # Returns the user matching the given keyword or raises RecordNotFound
  # Matches by login, mail, firstname+lastname, or display name
  # Implements a cache of users based on the keyword
  def user_for_login!(login)
    return @user_by_login[login] if @user_by_login.key?(login)

    begin
      # Load all users once and cache them for the entire import session
      @all_users ||= User.includes(:email_address).to_a

      user = Principal.detect_by_keyword(@all_users, login)

      if user.nil?
        raise ActiveRecord::RecordNotFound
      end

      @user_by_login[login] = user
    rescue ActiveRecord::RecordNotFound
      if import_param('use_anonymous')
        @user_by_login[login] = User.anonymous
      else
        @unfound_class = 'User'
        @unfound_key = login
        raise
      end
    end

    @user_by_login[login]
  end

  def user_id_for_login!(login)
    user = user_for_login!(login)
    user ? user.id : nil
  end

  # Returns the id for the given version or raises RecordNotFound.
  # Implements a cache of version ids based on version name
  # If add_versions is true and a valid name is given,
  # will create a new version and save it when it doesn't exist yet.
  def version_id_for_name!(project, name, add_versions)
    unless @version_id_by_name.key?(name)
      version = project.shared_versions.find_by_name(name)
      unless version
        if name && !name.empty? && add_versions
          version = project.versions.build(name: name)
          version.save
        else
          @unfound_class = 'Version'
          @unfound_key = name
          raise ActiveRecord::RecordNotFound, "No version named #{name}"
        end
      end
      @version_id_by_name[name] = version.id
    end
    @version_id_by_name[name]
  end

  def enumeration_id_for_name!(custom_field, name)
    unless @enumeration_id_by_name.key?(name)
      enumeration = custom_field.enumerations.find_by(name: name).try!(:id)
      if enumeration.nil?
        @unfound_class = 'CustomFieldEnumeration'
        @unfound_key = name
        raise ActiveRecord::RecordNotFound, "No enumeration named #{name}"
      end
      @enumeration_id_by_name[name] = enumeration
    end
    @enumeration_id_by_name[name]
  end

  def process_multivalue_custom_field(project, add_versions, issue, custom_field, csv_val)
    return [] if csv_val.blank?

    csv_val.split(',').map(&:strip).map do |val|
      if custom_field.field_format == 'version'
        version = version_id_for_name!(project, val, add_versions)
        version
      elsif custom_field.field_format == 'enumeration'
        enumeration_id_for_name!(custom_field, val)
      elsif custom_field.field_format == 'user'
        user = user_id_for_login!(val)
        if user.in?(custom_field.format.possible_values_records(custom_field, issue).map(&:id))
          user == User.anonymous.id ? nil : user.to_s
        end
      else
        val
      end
    end
  end

  def convert_to_boolean(raw_value)
    return_value_by raw_value, true, false
  end

  def convert_to_0_or_1(raw_value)
    return_value_by raw_value, '1', '0'
  end

  def return_value_by(raw_value, value_yes, value_no)
    case raw_value
    when I18n.t('general_text_yes')
      value_yes
    when I18n.t('general_text_no')
      value_no
    end
  end

  class RowFailed < RuntimeError
  end
end
