# frozen_string_literal: true

require File.expand_path('../test_helper', __dir__)

class ImporterControllerTest < ActionController::TestCase
  include ActiveJob::TestHelper

  fixtures :users

  def setup
    ActionController::Base.allow_forgery_protection = false
    @project = Project.create! name: 'foo', identifier: 'importer_controller_test'
    @tracker = Tracker.new(name: 'Defect')
    @tracker.default_status = IssueStatus.find_or_create_by!(name: 'New')
    @tracker.save!
    @project.trackers << @tracker
    @project.save!
    @project.enable_module!(:importer)
    @role = Role.create! name: 'ADMIN', permissions: %i[import view_issues]
    @user = create_user!(@role, @project)
    @iip = create_iip_for_multivalues!(@user, @project)
    @issue = create_issue!(@project, @user, { id: 70_385, tracker: @tracker })
    create_custom_fields!(@issue)
    create_versions!(@project)
    User.stubs(:current).returns(@user)
  end

  test 'should handle multiple values for versions' do
    assert issue_has_none_of_these_multival_versions?(@issue,
                                                      %w[Admin 2013-09-25])
    run_import_to_completion(build_params(update_issue: 'true'))
    assert_response :success
    @issue.reload
    assert issue_has_all_these_multival_versions?(@issue, %w[Admin 2013-09-25])
  end

  test 'should handle multiple values' do
    assert issue_has_none_of_these_multifield_vals?(@issue, %w[tag1 tag2])
    run_import_to_completion(build_params(update_issue: 'true'))
    assert_response :success
    @issue.reload
    assert issue_has_all_these_multifield_vals?(@issue, %w[tag1 tag2])
  end

  test 'should handle single-value fields' do
    assert_equal 'foobar', @issue.subject
    run_import_to_completion(build_params(update_issue: 'true'))
    assert_response :success
    @issue.reload
    assert_equal 'barfooz', @issue.subject
    assert_equal @user.today, @issue.start_date
  end

  test 'should reject csv exceeding row limit' do
    # Set max row limit to 2
    Setting.stubs(:plugin_redmine_importer).returns({ 'max_csv_rows' => '2' })

    # Create CSV with more than 2 data rows
    csv_data = "id,subject,tracker\n"
    csv_data += "1,Issue 1,Bug\n"
    csv_data += "2,Issue 2,Bug\n"
    csv_data += "3,Issue 3,Bug\n" # This makes it 3 data rows

    file = Tempfile.new(['test', '.csv'])
    file.write(csv_data)
    file.rewind

    post :match, params: {
      project_id: @project.identifier,
      file: Rack::Test::UploadedFile.new(file.path, 'text/csv'),
      wrapper: '"',
      splitter: ',',
      encoding: 'UTF-8'
    }

    assert_redirected_to project_importer_path(project_id: @project.identifier)
    assert flash[:error].include?('exceeds the maximum allowed rows')
    assert flash[:error].include?('Maximum: 2')
    assert flash[:error].include?('Actual: 3')
  ensure
    file.close
    file.unlink
  end

  test 'should accept csv within row limit' do
    # Set max row limit to 5
    Setting.stubs(:plugin_redmine_importer).returns({ 'max_csv_rows' => '5' })

    # Create CSV with 2 data rows
    csv_data = "id,subject,tracker\n"
    csv_data += "1,Issue 1,Bug\n"
    csv_data += "2,Issue 2,Bug\n"

    file = Tempfile.new(['test', '.csv'])
    file.write(csv_data)
    file.rewind

    post :match, params: {
      project_id: @project.identifier,
      file: Rack::Test::UploadedFile.new(file.path, 'text/csv'),
      wrapper: '"',
      splitter: ',',
      encoding: 'UTF-8'
    }

    assert_response :success
    assert_nil flash[:error]
  ensure
    file.close
    file.unlink
  end

  test 'should create issue if none exists' do
    Mailer.expects(:deliver_issue_add).never
    Issue.delete_all
    assert_equal 0, Issue.count
    run_import_to_completion(build_params)
    assert_response :success
    assert_equal 1, Issue.count
    issue = Issue.first
    assert_equal 'barfooz', issue.subject
  end

  test 'should send email when Send email notifications checkbox is checked and issue updated' do
    assert_equal 'foobar', @issue.subject
    Mailer.expects(:deliver_issue_edit)

    run_import_to_completion(build_params(update_issue: 'true', send_emails: 'true'))
    assert_response :success
    @issue.reload
    assert_equal 'barfooz', @issue.subject
  end

  test 'should send email when Send email notifications checkbox is checked and issue added' do
    assert_equal 'foobar', @issue.subject
    Mailer.expects(:deliver_issue_add)

    assert_equal 0, Issue.where(subject: 'barfooz').count
    run_import_to_completion(build_params(send_emails: 'true'))
    assert_response :success
    assert_equal 1, Issue.where(subject: 'barfooz').count
  end

  test 'should NOT send email when Send email notifications checkbox is unchecked' do
    assert_equal 'foobar', @issue.subject
    Mailer.expects(:deliver_issue_edit).never

    run_import_to_completion(build_params(update_issue: 'true'))
    assert_response :success
    @issue.reload
    assert_equal 'barfooz', @issue.subject
  end

  test 'should add watchers' do
    assert issue_has_none_of_these_watchers?(@issue, [@user])
    run_import_to_completion(build_params(update_issue: 'true'))
    assert_response :success
    @issue.reload
    assert issue_has_all_of_these_watchers?(@issue, [@user])
  end

  test 'should handle key value list value' do
    Mailer.expects(:deliver_issue_add).never
    IssueCustomField.where(name: 'Area').each { |icf| icf.update(multiple: false) }
    @iip.destroy
    @iip = create_iip!('KeyValueList', @user, @project)
    run_import_to_completion(build_params)
    assert_response :success
    assert keyval_vals_for(Issue.find_by!(subject: 'パンケーキ')) == ['Tokyo']
    assert keyval_vals_for(Issue.find_by!(subject: 'たこ焼き')) == ['Osaka']
    assert Issue.find_by(subject: 'サーターアンダギー').nil?
  end

  test 'should handle multiple key value list values' do
    Mailer.expects(:deliver_issue_add).never
    @iip.destroy
    @iip = create_iip!('KeyValueListMultiple', @user, @project)
    run_import_to_completion(build_params)
    assert_response :success
    assert keyval_vals_for(Issue.find_by!(subject: 'パンケーキ')) == ['Tokyo']
    assert keyval_vals_for(Issue.find_by!(subject: 'たこ焼き')) == ['Osaka']
    issue = Issue.find_by!(subject: 'タピオカ')
    assert(%w[Tokyo Osaka].all? { |area| area.in?(keyval_vals_for(Issue.find_by!(subject: 'タピオカ'))) })
    assert Issue.find_by(subject: 'サーターアンダギー').nil?
  end

  test 'should handle issue relation' do
    other_issue = create_issue!(@project, @user, { subject: 'other_issue' })
    @iip.update!(csv_data: "#,Subject,Duplicated issue ID\n#{@issue.id},set other issue relation,#{other_issue.id}\n")
    run_import_to_completion(build_params(update_issue: 'true', use_issue_id: '1').tap { |params|
                            params[:fields_map]['Duplicated issue ID'] = "issue_relation-#{IssueRelation::TYPE_DUPLICATED}"
                          })
    assert_response :success
    @issue.reload
    assert_equal 'set other issue relation', @issue.subject
    issue_relation = @issue.relations_to.first!
    assert_equal other_issue, issue_relation.issue_from
    assert_equal IssueRelation::TYPE_DUPLICATES, issue_relation.relation_type
    assert_equal 1, @issue.relations_to.count
  end

  test 'should handle parent issue defined after child in CSV using # column as unique key' do
    # CSV: Child issue (#=1, parent=2) comes before Parent issue (#=2)
    # Uses sequential numbers in # column as internal CSV reference (not DB ID)
    @iip.update!(csv_data: "#,Subject,Tracker,Status,Priority,Parent\n1,Child Issue,Defect,New,Critical,2\n2,Parent Issue,Defect,New,Critical,\n")
    run_import_to_completion({
      import_timestamp: @iip.created.strftime('%Y-%m-%d %H:%M:%S'),
      unique_field: '#',
      project_id: @project.id,
      fields_map: {
        '#' => 'standard_field-id',
        'Subject' => 'standard_field-subject',
        'Tracker' => 'standard_field-tracker',
        'Status' => 'standard_field-status',
        'Priority' => 'standard_field-priority',
        'Parent' => 'standard_field-parent_issue'
      }
    })
    assert_response :success
    assert !response.body.include?('Warning'), "Unexpected warning in response"

    child = Issue.find_by!(subject: 'Child Issue')
    parent = Issue.find_by!(subject: 'Parent Issue')
    assert_equal parent.id, child.parent_id
  end

  test 'should handle issue relation defined later in CSV with empty values skipped' do
    # CSV: #=2 comes first and references #=1 which comes later (descending order)
    # This matches Redmine export format where newer issues appear first
    # #=1 has empty relation value which should be skipped without warning
    @iip.update!(csv_data: "#,Subject,Tracker,Status,Priority,Related issue\n2,Issue Two,Defect,New,Critical,1\n1,Issue One,Defect,New,Critical,\"\"\n")
    run_import_to_completion({
      import_timestamp: @iip.created.strftime('%Y-%m-%d %H:%M:%S'),
      unique_field: '#',
      project_id: @project.id,
      fields_map: {
        '#' => 'standard_field-id',
        'Subject' => 'standard_field-subject',
        'Tracker' => 'standard_field-tracker',
        'Status' => 'standard_field-status',
        'Priority' => 'standard_field-priority',
        'Related issue' => "issue_relation-#{IssueRelation::TYPE_RELATES}"
      }
    })
    assert_response :success
    assert !response.body.include?('Warning'), "Unexpected warning: #{response.body}"

    issue_one = Issue.find_by!(subject: 'Issue One')
    issue_two = Issue.find_by!(subject: 'Issue Two')
    # issue_two should have a relation to issue_one (deferred resolution worked)
    assert_equal 1, issue_two.relations.count, "Expected issue_two to have 1 relation"
    relation = issue_two.relations.first
    assert_equal issue_one.id, relation.other_issue(issue_two).id
  end

  test 'should warn when deferred reference target is not found in CSV' do
    # CSV: Child issue references parent "999" which doesn't exist in CSV
    @iip.update!(csv_data: "#,Subject,Tracker,Status,Priority,Parent\n1,Orphan Issue,Defect,New,Critical,999\n")
    run_import_to_completion({
      import_timestamp: @iip.created.strftime('%Y-%m-%d %H:%M:%S'),
      unique_field: '#',
      project_id: @project.id,
      fields_map: {
        '#' => 'standard_field-id',
        'Subject' => 'standard_field-subject',
        'Tracker' => 'standard_field-tracker',
        'Status' => 'standard_field-status',
        'Priority' => 'standard_field-priority',
        'Parent' => 'standard_field-parent_issue'
      }
    })
    assert_response :success
    assert response.body.include?('Warning')
    assert response.body.include?('999')
    assert response.body.include?('never resolved')

    orphan = Issue.find_by!(subject: 'Orphan Issue')
    assert_nil orphan.parent_id
  end

  test 'should error when assigned_to is missing' do
    @iip.update!(csv_data: "#,Subject,assigned_to\n#{@issue.id},barfooz,JohnDoe\n")
    @issue.reload.update!(assigned_to: @user)
    run_import_to_completion(build_params(update_issue: 'true').tap { |params|
                            params[:fields_map]['assigned_to'] = 'standard_field-assigned_to'
                          })
    assert_response :success
    assert response.body.include?('Warning')
    @issue.reload
    assert_equal 'foobar', @issue.subject
    assert_equal @user, @issue.assigned_to
  end

  test 'should unset assigned_to when assigned_to user is not assignable' do
    User.create!(login: 'john', firstname: 'John', lastname: 'Doe', mail: 'john.doe@example.com')
    @iip.update!(csv_data: "#,Subject,assigned_to\n#{@issue.id},barfooz,john\n")
    run_import_to_completion(build_params(update_issue: 'true').tap { |params|
                            params[:fields_map]['assigned_to'] = 'standard_field-assigned_to'
                          })
    assert_response :success
    assert !response.body.include?('Warning')
    @issue.reload
    assert_equal 'barfooz', @issue.subject
    assert_nil @issue.assigned_to
  end

  test 'should error when user type CF value is missing' do
    assigned_by_field = create_multivalue_field!('assigned_by', 'user', @issue.project)
    @tracker.custom_fields << assigned_by_field
    @issue.reload
    @issue.custom_field_values.detect { |cfv| cfv.custom_field == assigned_by_field }.value = @user
    @iip.update!(csv_data: "#,Subject,assigned_by\n#{@issue.id},barfooz,JeanDoe\n")
    @issue.update!(assigned_to: @user)
    run_import_to_completion(build_params(update_issue: 'true').tap { |params|
                            params[:fields_map]['assigned_by'] = 'standard_field-assigned_by'
                          })
    assert_response :success
    assert response.body.include?('Warning')
    @issue.reload
    assert_equal 'foobar', @issue.subject
    assert_equal @user.name, @issue.custom_value_for(assigned_by_field).value
  end

  test 'should not error when assigned_to is missing but use_anonymous is true' do
    @iip.update!(csv_data: "#,Subject,assigned_to\n#{@issue.id},barfooz,JohnDoe\n")
    @issue.reload.update!(assigned_to: @user)
    run_import_to_completion(build_params(update_issue: 'true', use_anonymous: 'true').tap { |params|
                            params[:fields_map]['assigned_to'] = 'standard_field-assigned_to'
                          })
    assert_response :success
    assert !response.body.include?('Warning')
    @issue.reload
    assert_equal 'barfooz', @issue.subject
    assert_nil @issue.assigned_to
  end

  test 'should match assigned_to by user display name' do
    user = User.find_by_login('jsmith')
    Member.create!(user: user, project: @project, roles: [@role])

    @iip.update!(csv_data: "#,Subject,assigned_to\n#{@issue.id},barfooz,#{user.name}\n")
    run_import_to_completion(build_params(update_issue: 'true').tap { |params|
                            params[:fields_map]['assigned_to'] = 'standard_field-assigned_to'
                          })
    assert_response :success
    assert_not response.body.include?('Warning')
    @issue.reload
    assert_equal 'barfooz', @issue.subject
    assert_equal user, @issue.assigned_to
  end

  test 'should not error when user type CF value is missing but use_anonymous is true' do
    assigned_by_field = create_multivalue_field!('assigned_by', 'user', @issue.project)
    @tracker.custom_fields << assigned_by_field
    @issue.reload
    @issue.custom_field_values.detect { |cfv| cfv.custom_field == assigned_by_field }.value = @user
    @iip.update!(csv_data: "#,Subject,assigned_by\n#{@issue.id},barfooz,JeanDoe\n")
    @issue.update!(assigned_to: @user)
    run_import_to_completion(build_params(update_issue: 'true', use_anonymous: 'true').tap { |params|
                            params[:fields_map]['assigned_by'] = 'custom_field-assigned_by'
                          })
    assert_response :success
    assert !response.body.include?('Warning')
    @issue.reload
    assert_equal 'barfooz', @issue.subject
    assert_equal '', @issue.custom_value_for(assigned_by_field).value
  end

  test 'should not error when user type CF value is not listed in possible values' do
    User.create!(login: 'john', firstname: 'John', lastname: 'Doe', mail: 'john.doe@example.com')
    assigned_by_field = create_multivalue_field!('assigned_by', 'user', @issue.project)
    @tracker.custom_fields << assigned_by_field
    @issue.reload
    @issue.custom_field_values.detect { |cfv| cfv.custom_field == assigned_by_field }.value = @user
    @iip.update!(csv_data: "#,Subject,assigned_by\n#{@issue.id},barfooz,john\n")
    @issue.update!(assigned_to: @user)
    run_import_to_completion(build_params(update_issue: 'true', use_anonymous: 'true').tap { |params|
                            params[:fields_map]['assigned_by'] = 'custom_field-assigned_by'
                          })
    assert_response :success
    assert !response.body.include?('Warning')
    @issue.reload
    assert_equal 'barfooz', @issue.subject
    assert_equal '', @issue.custom_value_for(assigned_by_field).value
  end

  test 'should reset pk sequence' do
    return unless ActiveRecord::Base.connection.respond_to?(:set_pk_sequence!)
    return unless ActiveRecord::Base.connection.respond_to?(:reset_pk_sequence!)

    ActiveRecord::Base.connection.set_pk_sequence!('issues', 4422)

    @iip.update!(csv_data: "#,Subject,Tracker,Priority\n4423,test,Defect,Critical\n")
    run_import_to_completion(build_params(use_issue_id: '1'))
    assert_response :success
    assert !response.body.include?('Warning')

    issue = Issue.new
    issue.project = @project
    issue.subject = 'foobar'
    issue.priority = IssuePriority.find_by!(name: 'Critical')
    issue.tracker = @project.trackers.first
    issue.author = @user
    issue.status = IssueStatus.find_by!(name: 'New')
    issue.save!
  end

  test "should NOT change an open issue's parent to an closed issue" do
    closed_status = IssueStatus.find_or_create_by!(name: 'Closed', is_closed: true)
    parent = create_issue!(@project, @user, status: closed_status)
    @iip.update!(csv_data: "#,Parent\n#{@issue.id},#{parent.id}\n")
    run_import_to_completion(build_params(update_issue: 'true', use_issue_id: '1'))
    assert_response :success
    assert response.body.include?('Error')
    assert_nil @issue.reload.parent
  end

  test 'should NOT close an issue having open children' do
    @child = create_issue!(@project, @user, parent_id: @issue.id)
    assert @issue.children.include?(@child)
    assert !@issue.status.is_closed?
    assert !@child.status.is_closed?
    IssueStatus.find_or_create_by!(name: 'Closed', is_closed: true)
    @iip.update!(csv_data: "#,Status\n#{@issue.id},Closed\n")
    run_import_to_completion(build_params(update_issue: 'true', use_issue_id: '1'))
    assert_response :success
    assert response.body.include?('Error')
    assert !@issue.reload.status.is_closed?
  end

  test 'should NOT reopen an issue having closed parent' do
    closed_status = IssueStatus.find_or_create_by!(name: 'Closed', is_closed: true)
    new_issue = create_issue!(@project, @user, status: closed_status)
    @issue.reload.update!(status: closed_status, parent_id: new_issue.id)
    @iip.update!(csv_data: "#,Status\n#{@issue.id},New\n")
    run_import_to_completion(build_params(update_issue: 'true', use_issue_id: '1'))
    assert_response :success
    assert response.body.include?('Error')
    assert @issue.reload.status.is_closed?
  end

  test 'should handle date custom field on create' do
    start_date_field = create_date_custom_field!('StartDate', @project)
    due_date_field = create_date_custom_field!('DueDate', @project)
    @tracker.custom_fields << start_date_field
    @tracker.custom_fields << due_date_field
    Issue.delete_all
    @iip.update!(csv_data: "#,Subject,Tracker,Status,Priority,StartDate,DueDate\n1,Task with dates,Defect,New,Critical,2023-05-15,2023-06-30\n")
    run_import_to_completion(build_params.tap { |params|
      params[:fields_map]['StartDate'] = 'custom_field-StartDate'
      params[:fields_map]['DueDate'] = 'custom_field-DueDate'
    })
    assert_response :success
    assert !response.body.include?('Warning')
    assert_equal 1, Issue.count
    issue = Issue.first
    assert_equal 'Task with dates', issue.subject
    assert_equal '2023-05-15', issue.custom_value_for(start_date_field).value
    assert_equal '2023-06-30', issue.custom_value_for(due_date_field).value
  end

  test 'should handle date custom field on update' do
    start_date_field = create_date_custom_field!('StartDate', @project)
    @tracker.custom_fields << start_date_field
    @issue.reload
    @issue.custom_field_values.detect { |cfv| cfv.custom_field == start_date_field }.value = '2023-01-01'
    @issue.save!
    @iip.update!(csv_data: "#,Subject,StartDate\n#{@issue.id},Updated task,2023-12-25\n")
    run_import_to_completion(build_params(update_issue: 'true').tap { |params|
      params[:fields_map]['StartDate'] = 'custom_field-StartDate'
    })
    assert_response :success
    assert !response.body.include?('Warning')
    @issue.reload
    assert_equal 'Updated task', @issue.subject
    assert_equal '2023-12-25', @issue.custom_value_for(start_date_field).value
  end

  test 'should handle blank date custom field' do
    start_date_field = create_date_custom_field!('StartDate', @project)
    @tracker.custom_fields << start_date_field
    Issue.delete_all
    @iip.update!(csv_data: "#,Subject,Tracker,Status,Priority,StartDate\n1,Task with blank date,Defect,New,Critical,\n")
    run_import_to_completion(build_params.tap { |params|
      params[:fields_map]['StartDate'] = 'custom_field-StartDate'
    })
    assert_response :success
    assert !response.body.include?('Warning')
    assert_equal 1, Issue.count
    issue = Issue.first
    assert_equal 'Task with blank date', issue.subject
    # Blank date values are stored as empty strings, not nil
    assert_equal '', issue.custom_value_for(start_date_field).value
  end

  test 'should handle invalid date custom field value' do
    invalid_date_field = create_date_custom_field!('InvalidDate', @project)
    @tracker.custom_fields << invalid_date_field
    Issue.delete_all
    @iip.update!(csv_data: "#,Subject,Tracker,Status,Priority,InvalidDate\n1,Task with invalid date,Defect,New,Critical,not-a-date\n")
    run_import_to_completion(build_params.tap { |params|
      params[:fields_map]['InvalidDate'] = 'custom_field-InvalidDate'
    })
    assert_response :success
    assert response.body.include?('Warning')
    assert_equal 0, Issue.count
  end

  test 'should handle start_date with different format than setting' do
    Issue.delete_all
    with_settings :date_format => '%Y-%m-%d' do
      @iip.update!(csv_data: "#,Subject,Tracker,Status,Priority,Start date\n1,Task with different date format,Defect,New,Critical,15/05/2023\n")
      run_import_to_completion(build_params.tap { |params|
        params[:fields_map]['Start date'] = 'standard_field-start_date'
      })
      assert_response :success
      assert !response.body.include?('Warning')
      assert_equal 1, Issue.count
      issue = Issue.first
      assert_equal 'Task with different date format', issue.subject
      assert_equal Date.new(2023, 5, 15), issue.start_date
    end
  end

  test 'should redirect with error when encoding does not match file' do
    # CSV including Shift-JIS bytes (not UTF-8)
    sjis_csv = "id,件名\n1,テスト件名\n".encode('Shift_JIS')

    file = Tempfile.new(['test', '.csv'])
    file.binmode
    file.write(sjis_csv)
    file.rewind

    post :match, params: {
      project_id: @project.identifier,
      file: Rack::Test::UploadedFile.new(file.path, 'text/csv'),
      wrapper: '"',
      splitter: ',',
      encoding: 'U'  # Incorrectly set to UTF-8
    }

    assert_redirected_to project_importer_path(project_id: @project.identifier)
    assert flash[:error].present?, 'encoding mismatch error should be shown'
    assert flash[:error].encoding == Encoding::UTF_8, 'flash must be UTF-8'
  ensure
    file.close
    file.unlink
  end

  test 'should redirect with error when EUC-JP file is uploaded with UTF-8 encoding' do
    # Regression test: force_encoding('UTF-8').encode('UTF-8') was a no-op in Ruby
    # (same-encoding optimization), so EUC-JP bytes were never validated.
    euc_csv = "id,件名\n1,テスト件名\n".encode('EUC-JP')

    file = Tempfile.new(['test', '.csv'])
    file.binmode
    file.write(euc_csv)
    file.rewind

    post :match, params: {
      project_id: @project.identifier,
      file: Rack::Test::UploadedFile.new(file.path, 'text/csv'),
      wrapper: '"',
      splitter: ',',
      encoding: 'U'  # Incorrectly set to UTF-8
    }

    assert_redirected_to project_importer_path(project_id: @project.identifier)
    assert flash[:error].present?, 'encoding mismatch error should be shown'
    assert_equal Encoding::UTF_8, flash[:error].encoding
  ensure
    file.close
    file.unlink
  end

  test 'should proceed normally when encoding matches file' do
    utf8_csv = "#,Subject\n1,テスト件名\n"

    file = Tempfile.new(['test', '.csv'])
    file.binmode
    file.write(utf8_csv)
    file.rewind

    post :match, params: {
      project_id: @project.identifier,
      file: Rack::Test::UploadedFile.new(file.path, 'text/csv'),
      wrapper: '"',
      splitter: ',',
      encoding: 'U'
    }

    assert_response :success
    assert_nil flash[:error]
  ensure
    file.close
    file.unlink
  end

  test 'should proceed normally when EUC-JP encoding matches file' do
    euc_csv = "#,Subject\n1,テスト件名\n".encode('EUC-JP')

    file = Tempfile.new(['test', '.csv'])
    file.binmode
    file.write(euc_csv)
    file.rewind

    post :match, params: {
      project_id: @project.identifier,
      file: Rack::Test::UploadedFile.new(file.path, 'text/csv'),
      wrapper: '"',
      splitter: ',',
      encoding: 'EUC'
    }

    assert_response :success
    assert_nil flash[:error]
  ensure
    file.close
    file.unlink
  end

  test 'should proceed normally when Shift_JIS encoding matches file' do
    sjis_csv = "#,Subject\n1,テスト件名\n".encode('Shift_JIS')

    file = Tempfile.new(['test', '.csv'])
    file.binmode
    file.write(sjis_csv)
    file.rewind

    post :match, params: {
      project_id: @project.identifier,
      file: Rack::Test::UploadedFile.new(file.path, 'text/csv'),
      wrapper: '"',
      splitter: ',',
      encoding: 'S'
    }

    assert_response :success
    assert_nil flash[:error]
  ensure
    file.close
    file.unlink
  end

  test 'should redirect with error when CSV has missing header columns with non-ASCII content' do
    # The second column is empty, causing a nil header, and also includes non-ASCII characters.
    csv_content = "id,,件名\n1,,テスト\n"

    file = Tempfile.new(['test', '.csv'])
    file.binmode
    file.write(csv_content)
    file.rewind

    post :match, params: {
      project_id: @project.identifier,
      file: Rack::Test::UploadedFile.new(file.path, 'text/csv'),
      wrapper: '"',
      splitter: ',',
      encoding: 'U'
    }

    assert_redirected_to project_importer_path(project_id: @project.identifier)
    assert flash[:error].present?
    assert_equal Encoding::UTF_8, flash[:error].encoding
  ensure
    file.close
    file.unlink
  end

  test 'should use id-based search when use_issue_id is true' do
    # Create parent issue (id will be auto-generated)
    parent = create_issue!(@project, @user, subject: 'Parent Issue')

    # With use_issue_id=true, parent should be found by id
    @iip.update!(csv_data: "#,Subject,Tracker,Status,Priority,Parent\n100,Child A,Defect,New,Critical,#{parent.id}\n")
    run_import_to_completion(build_params(use_issue_id: '1'))
    assert_response :success
    assert !response.body.include?('Warning')

    child_a = Issue.find(100)
    assert_equal parent.id, child_a.parent_id
  end

  test 'should not use id-based search when use_issue_id is false' do
    # Create parent issue (id will be auto-generated)
    parent = create_issue!(@project, @user, subject: 'Parent Issue')

    # With use_issue_id=false and unique_field='#' -> 'standard_field-id'
    # Before fix: Would incorrectly use id-based search
    # After fix: Uses query filter which should fail or behave differently
    @iip.update!(csv_data: "#,Subject,Tracker,Status,Priority,Parent\n101,Child B,Defect,New,Critical,#{parent.id}\n")
    run_import_to_completion(build_params) # use_issue_id defaults to false
    assert_response :success

    # After the fix, since 'standard_field-id' is not a valid IssueQuery filter,
    # the parent lookup should fail and produce a warning or error
    child_b = Issue.find_by(subject: 'Child B')

    # The expected behavior after fix: either warning is shown, or parent is not set
    # (depending on how IssueQuery handles invalid filters)
    if child_b
      # If issue was created, parent should not be set correctly
      # because the query filter 'standard_field-id' is invalid
      assert_nil child_b.parent_id,
        'Parent should not be set when use_issue_id=false with standard_field-id as unique_attr'
    else
      # Issue creation failed, check for warning
      assert response.body.include?('Warning'),
        'Should show warning when using standard_field-id without use_issue_id=true'
    end
  end

  # --- Batched import (acceptance tests) ---
  # The import must follow Redmine core's design: POST :result only stores the
  # import settings and redirects to the run page; each POST :run processes at
  # most max_items_per_request rows (or 10 seconds) and redirects back to run
  # until every row is consumed, then redirects to the result page.

  test 'should import in batches across multiple run requests and resume' do
    ImporterController.any_instance.stubs(:max_items_per_request).returns(2)
    @iip.update!(csv_data: "#,Subject,Tracker,Status,Priority\n" \
                           "1,Batch One,Defect,New,Critical\n" \
                           "2,Batch Two,Defect,New,Critical\n" \
                           "3,Batch Three,Defect,New,Critical\n")

    assert_no_difference 'Issue.count' do
      post :result, params: batch_run_params
      assert_redirected_to "/projects/#{@project.identifier}/importer/run"
    end

    assert_difference 'Issue.count', 2 do
      post :run, params: { project_id: @project.identifier }
      assert_redirected_to "/projects/#{@project.identifier}/importer/run"
    end

    assert_difference 'Issue.count', 1 do
      post :run, params: { project_id: @project.identifier }
      assert_redirected_to "/projects/#{@project.identifier}/importer/result"
    end

    assert @iip.reload.finished, 'import should be marked as finished'

    get :result, params: { project_id: @project.identifier }
    assert_response :success
    %w[Batch\ One Batch\ Two Batch\ Three].each do |subject|
      assert Issue.exists?(subject: subject), "expected issue '#{subject}' to be created"
    end
  end

  test 'should resolve parent defined in a later batch' do
    ImporterController.any_instance.stubs(:max_items_per_request).returns(1)
    @iip.update!(csv_data: "#,Subject,Tracker,Status,Priority,Parent\n" \
                           "1,Batch Child,Defect,New,Critical,2\n" \
                           "2,Batch Parent,Defect,New,Critical,\n")

    run_import_to_completion(batch_run_params(with_parent: true))
    assert_response :success
    assert_not response.body.include?('Warning'), "unexpected warning: #{response.body}"

    child = Issue.find_by!(subject: 'Batch Child')
    parent = Issue.find_by!(subject: 'Batch Parent')
    assert_equal parent.id, child.parent_id
  end

  test 'should split update mode import across multiple run requests' do
    ImporterController.any_instance.stubs(:max_items_per_request).returns(2)
    second = create_issue!(@project, @user, { id: 70_386, subject: 'second' })
    third = create_issue!(@project, @user, { id: 70_387, subject: 'third' })
    @iip.update!(csv_data: "#,Subject\n" \
                           "#{@issue.id},Updated One\n" \
                           "#{second.id},Updated Two\n" \
                           "#{third.id},Updated Three\n")
    params = {
      import_timestamp: @iip.reload.created.strftime('%Y-%m-%d %H:%M:%S'),
      unique_field: '#',
      project_id: @project.identifier,
      update_issue: 'true',
      use_issue_id: '1',
      fields_map: {
        '#' => 'standard_field-id',
        'Subject' => 'standard_field-subject'
      }
    }

    assert_no_difference 'Issue.count' do
      post :result, params: params
      assert_redirected_to "/projects/#{@project.identifier}/importer/run"

      post :run, params: { project_id: @project.identifier }
      assert_redirected_to "/projects/#{@project.identifier}/importer/run"
      assert_equal 'Updated Two', second.reload.subject
      assert_equal 'third', third.reload.subject, 'third row must not be processed in the first batch'

      post :run, params: { project_id: @project.identifier }
      assert_redirected_to "/projects/#{@project.identifier}/importer/result"
      assert_equal 'Updated Three', third.reload.subject
    end
    assert_equal 'Updated One', @issue.reload.subject
  end

  test 'should record failed rows without retrying them and keep counters across batches' do
    ImporterController.any_instance.stubs(:max_items_per_request).returns(1)
    @iip.update!(csv_data: "#,Subject,Tracker,Status,Priority,Start date\n" \
                           "1,Batch Good One,Defect,New,Critical,2026-08-01\n" \
                           "2,Batch Broken,Defect,New,Critical,not-a-date\n" \
                           "3,Batch Good Two,Defect,New,Critical,2026-08-02\n")
    params = batch_run_params(extra_fields: { 'Start date' => 'standard_field-start_date' })

    post :result, params: params
    assert_redirected_to "/projects/#{@project.identifier}/importer/run"

    assert_difference 'Issue.count', 1 do
      post :run, params: { project_id: @project.identifier }
      assert_redirected_to "/projects/#{@project.identifier}/importer/run"
    end

    # The broken row must be recorded as failed and never retried
    assert_no_difference 'Issue.count' do
      post :run, params: { project_id: @project.identifier }
      assert_redirected_to "/projects/#{@project.identifier}/importer/run"
    end

    assert_difference 'Issue.count', 1 do
      post :run, params: { project_id: @project.identifier }
      assert_redirected_to "/projects/#{@project.identifier}/importer/result"
    end

    get :result, params: { project_id: @project.identifier }
    assert_response :success
    assert response.body.include?('not-a-date'),
           'failed row should be listed on the result page'
    assert response.body.include?('Batch Broken'),
           'failed row values should be listed on the result page'
    assert_nil Issue.find_by(subject: 'Batch Broken')
  end

  test 'run page should show import progress' do
    ImporterController.any_instance.stubs(:max_items_per_request).returns(1)
    @iip.update!(csv_data: "#,Subject,Tracker,Status,Priority\n" \
                           "1,Batch One,Defect,New,Critical\n" \
                           "2,Batch Two,Defect,New,Critical\n")

    post :result, params: batch_run_params
    get :run, params: { project_id: @project.identifier }
    assert_response :success
    assert_select '#import-progress'
  end

  test 'should roll back the whole batch when a request fails mid-batch and not duplicate rows on retry' do
    @iip.update!(csv_data: "#,Subject,Tracker,Status,Priority\n" \
                           "1,Batch One,Defect,New,Critical\n" \
                           "2,Batch Two,Defect,New,Critical\n" \
                           "3,Batch Three,Defect,New,Critical\n")
    post :result, params: batch_run_params
    assert_redirected_to "/projects/#{@project.identifier}/importer/run"

    # Fail on the third row of the first batch with an error the row loop
    # does not rescue
    ImporterController.any_instance.stubs(:update_project_issues_stat)
                      .returns(nil).then.returns(nil).then.raises(RuntimeError, 'boom')
    assert_no_difference 'Issue.count' do
      assert_raises(RuntimeError) do
        post :run, params: { project_id: @project.identifier }
      end
    end
    ImporterController.any_instance.unstub(:update_project_issues_stat)

    # The retry must import every row exactly once
    assert_difference 'Issue.count', 3 do
      post :run, params: { project_id: @project.identifier }
      assert_redirected_to "/projects/#{@project.identifier}/importer/result"
    end
    %w[One Two Three].each do |n|
      assert_equal 1, Issue.where(subject: "Batch #{n}").count
    end
  end

  test 'should fail the row instead of crashing when a cached issue was deleted between batches' do
    ImporterController.any_instance.stubs(:max_items_per_request).returns(1)
    key_field = IssueCustomField.create!(name: 'Key', field_format: 'string',
                                         is_filter: true, is_for_all: true)
    @tracker.custom_fields << key_field
    @tracker.save!
    @iip.update!(csv_data: "Key,Subject,Tracker,Status,Priority,Parent\n" \
                           "P1,Batch Parent,Defect,New,Critical,\n" \
                           "C1,Batch Child,Defect,New,Critical,P1\n")
    post :result, params: {
      import_timestamp: @iip.reload.created.strftime('%Y-%m-%d %H:%M:%S'),
      unique_field: 'Key',
      project_id: @project.identifier,
      fields_map: {
        'Key' => 'custom_field-Key',
        'Subject' => 'standard_field-subject',
        'Tracker' => 'standard_field-tracker',
        'Status' => 'standard_field-status',
        'Priority' => 'standard_field-priority',
        'Parent' => 'standard_field-parent_issue'
      }
    }
    assert_redirected_to "/projects/#{@project.identifier}/importer/run"

    post :run, params: { project_id: @project.identifier }
    Issue.find_by!(subject: 'Batch Parent').destroy

    post :run, params: { project_id: @project.identifier }
    assert_redirected_to "/projects/#{@project.identifier}/importer/result"

    get :result, params: { project_id: @project.identifier }
    assert_response :success
    child = Issue.find_by!(subject: 'Batch Child')
    assert_nil child.parent_id
  end

  test 'should clean up stale imports only when the import finishes' do
    ImporterController.any_instance.stubs(:max_items_per_request).returns(1)
    stale = ImportInProgress.create!(user: User.find_by!(login: 'alice'),
                                     created: Time.new - 4 * 24 * 60 * 60,
                                     csv_data: "Subject\nstale\n",
                                     encoding: 'U', col_sep: ',', quote_char: '"')
    @iip.update!(csv_data: "#,Subject,Tracker,Status,Priority\n" \
                           "1,Batch One,Defect,New,Critical\n" \
                           "2,Batch Two,Defect,New,Critical\n")

    post :result, params: batch_run_params
    post :run, params: { project_id: @project.identifier }
    assert ImportInProgress.exists?(stale.id),
           'an unfinished batch must not garbage-collect other imports'

    post :run, params: { project_id: @project.identifier }
    assert_redirected_to "/projects/#{@project.identifier}/importer/result"
    assert_not ImportInProgress.exists?(stale.id),
               'finishing the import must garbage-collect stale imports'
  end

  test 'should record a row failure when the issue id is already taken' do
    @iip.update!(csv_data: "#,Subject,Tracker,Status,Priority\n" \
                           "#{@issue.id},Duplicate Id,Defect,New,Critical\n" \
                           "70999,Batch Fresh,Defect,New,Critical\n")
    run_import_to_completion(batch_run_params(extra: { use_issue_id: '1' }))
    assert_response :success
    assert_equal 'foobar', @issue.reload.subject, 'the existing issue must not be touched'
    assert Issue.exists?(id: 70_999), 'rows after the conflicting one must still be imported'
    assert response.body.include?(I18n.t(:error_issue_id_taken))
  end

  # --- Mapping form resubmission ---
  # Pressing the browser's back button from the progress page and submitting
  # the mapping form again must never restart the import (that would
  # duplicate the already imported rows), but it must not cut the running
  # import off with a misleading "superseded" error either: the user is sent
  # back to the import they already started.

  test 'should redirect a resubmitted mapping form to the progress page while the import is running' do
    ImporterController.any_instance.stubs(:max_items_per_request).returns(1)
    @iip.update!(csv_data: "#,Subject,Tracker,Status,Priority\n" \
                           "1,Resubmit One,Defect,New,Critical\n" \
                           "2,Resubmit Two,Defect,New,Critical\n" \
                           "3,Resubmit Three,Defect,New,Critical\n")
    params = batch_run_params

    post :result, params: params
    assert_redirected_to "/projects/#{@project.identifier}/importer/run"
    post :run, params: { project_id: @project.identifier }
    assert_equal 1, @iip.reload.position

    # Browser back + "Import" again resubmits the very same mapping form
    assert_no_difference 'Issue.count' do
      post :result, params: params
    end
    assert_redirected_to "/projects/#{@project.identifier}/importer/run"
    assert_nil flash[:error], 'a resubmitted form of a running import must not show an error'
    assert_equal I18n.t(:notice_import_already_running), flash[:notice]
    @iip.reload
    assert_not @iip.finished, 'the running import must not be cut off'
    assert_equal 1, @iip.position, 'the import progress must be preserved'

    # The progress page's polling picks the import up where it left off
    post :run, params: { project_id: @project.identifier }
    assert_redirected_to "/projects/#{@project.identifier}/importer/run"
    post :run, params: { project_id: @project.identifier }
    assert_redirected_to "/projects/#{@project.identifier}/importer/result"
    %w[One Two Three].each do |n|
      assert_equal 1, Issue.where(subject: "Resubmit #{n}").count,
                   "row 'Resubmit #{n}' must be imported exactly once"
    end
  end

  test 'should redirect a resubmitted mapping form to the result page after the import finished' do
    @iip.update!(csv_data: "#,Subject,Tracker,Status,Priority\n" \
                           "1,Batch One,Defect,New,Critical\n")
    params = batch_run_params

    run_import_to_completion(params)
    assert_equal 1, Issue.where(subject: 'Batch One').count

    # Re-submitting the same mapping form must not restart the import; the
    # user is shown the report of the import that already ran instead.
    assert_no_difference 'Issue.count' do
      post :result, params: params
    end
    assert_redirected_to "/projects/#{@project.identifier}/importer/result"
    assert_nil flash[:error],
               'a resubmitted form of a finished import must not show an error'
    assert_equal I18n.t(:notice_import_already_finished), flash[:notice],
                 'the user must be told the shown report is not a fresh import'
  end

  test 'should reject a mapping form that was superseded by a newer upload' do
    params = batch_run_params # captures the current form timestamp

    # Uploading a new file replaces the ImportInProgress record (see :match),
    # so the old form's timestamp no longer matches: that form really was
    # superseded by another import and must keep being rejected.
    @iip.update!(created: @iip.created + 1.hour)

    assert_no_difference 'Issue.count' do
      post :result, params: params
    end
    assert_response :success
    assert_equal I18n.t(:error_import_superseded), flash[:error]
  end

  test 'run without import in progress should redirect to importer index' do
    ImportInProgress.delete_all
    post :run, params: { project_id: @project.identifier }
    assert_redirected_to project_importer_path(project_id: @project.identifier)
  end

  # --- Cross-project protection ---
  # An import started on one project must not be visible or resumable through
  # another project's URL: the batch target project is derived from the URL,
  # so a foreign URL would import the remaining rows into the wrong project.
  # run/result must also be covered by the :import permission (project module
  # enabled and role permission).

  test 'should not show run progress via another project URL' do
    @other_project = create_other_project!
    @iip.update!(csv_data: cross_project_csv)
    post :result, params: batch_run_params
    assert_redirected_to "/projects/#{@project.identifier}/importer/run"

    get :run, params: { project_id: @other_project.identifier }
    assert_redirected_to project_importer_path(project_id: @other_project.identifier)
    assert flash[:error].present?,
           'a foreign project URL must not show the progress page'
  end

  test 'should not process batches via another project URL' do
    @other_project = create_other_project!
    @iip.update!(csv_data: cross_project_csv)
    post :result, params: batch_run_params

    assert_no_difference 'Issue.count' do
      post :run, params: { project_id: @other_project.identifier }
    end
    assert_redirected_to project_importer_path(project_id: @other_project.identifier)
    assert_equal 0, @other_project.issues.count,
                 'no row may be imported into the project from the URL'
    assert_not @iip.reload.finished,
               'the import must not advance through a foreign project URL'
  end

  test 'should not show the result of an import finished on another project' do
    @other_project = create_other_project!
    @iip.update!(csv_data: cross_project_csv)
    run_import_to_completion(batch_run_params)
    assert_response :success

    get :result, params: { project_id: @other_project.identifier }
    assert_response :success
    assert flash[:error].present?,
           'a foreign project URL must not show the import result'
  end

  test 'should not start an import whose mapping was submitted to another project' do
    @other_project = create_other_project!
    assert_no_difference 'Issue.count' do
      post :result, params: batch_run_params.merge(project_id: @other_project.identifier)
    end
    assert_response :success
    assert flash[:error].present?
    assert @iip.reload.settings.blank?,
           'the mapping must not be stored for a foreign project'
  end

  test 'should refuse the run page when the importer module is disabled on the project' do
    @project.disable_module!(:importer)
    get :run, params: { project_id: @project.identifier }
    assert_response :forbidden
  end

  test 'should refuse to process a batch when the importer module is disabled on the project' do
    @iip.update!(csv_data: cross_project_csv)
    post :result, params: batch_run_params
    @project.disable_module!(:importer)

    assert_no_difference 'Issue.count' do
      post :run, params: { project_id: @project.identifier }
    end
    assert_response :forbidden
  end

  test 'should refuse the result page when the importer module is disabled on the project' do
    @project.disable_module!(:importer)
    get :result, params: { project_id: @project.identifier }
    assert_response :forbidden
  end

  test 'should refuse the run page for a user without the import permission' do
    role = Role.create! name: 'NO_IMPORT', permissions: %i[view_issues]
    user = User.new(firstname: 'No', lastname: 'Import', mail: 'no.import@example.com')
    user.login = 'noimport'
    membership = user.memberships.build(project: @project)
    membership.roles << role
    membership.principal = user
    user.pref.auto_watch_on = nil if Redmine::VERSION.to_s.to_f >= 5.1
    user.save!
    User.stubs(:current).returns(user)

    get :run, params: { project_id: @project.identifier }
    assert_response :forbidden
  end

  # --- Per-project isolation of match ---
  # Starting an import must only replace the user's previous import on the
  # same project: an import the user has in progress on another project is
  # independent and must not be discarded.

  test 'should keep an import running on another project when a new one is matched' do
    @iip.update!(csv_data: cross_project_csv)
    post :result, params: batch_run_params
    assert_redirected_to "/projects/#{@project.identifier}/importer/run"
    settings_before = @iip.reload.settings
    assert settings_before.present?

    @other_project = create_other_project!
    post_match!(@other_project,
                "#,Subject,Tracker,Status,Priority\n" \
                "70011,Other One,Defect,New,Critical\n")
    assert_response :success

    assert ImportInProgress.exists?(@iip.id),
           'match on another project must not delete the running import'
    @iip.reload
    assert_equal settings_before, @iip.settings,
                 'the running import must keep its stored mapping'
    assert_equal 2, ImportInProgress.where(user_id: @user.id).count,
                 'each project keeps its own import in progress'

    # The interrupted project can still finish its import afterwards
    post :run, params: { project_id: @project.identifier }
    assert_redirected_to "/projects/#{@project.identifier}/importer/result"
    assert_equal 3, @project.issues.where('subject LIKE ?', 'Cross%').count
  end

  test 'should replace the previous import when matched again on the same project' do
    @iip.update!(csv_data: cross_project_csv)
    post :result, params: batch_run_params
    assert @iip.reload.settings.present?

    post_match!(@project,
                "#,Subject,Tracker,Status,Priority\n" \
                "70012,Fresh One,Defect,New,Critical\n")
    assert_response :success

    rows = ImportInProgress.where(user_id: @user.id, project_id: @project.id)
    assert_equal 1, rows.count, 'the same project keeps a single import in progress'
    assert_includes rows.first.csv_data, 'Fresh One'
    assert rows.first.settings.blank?, 'a re-matched import starts from scratch'
  end

  test 'should run imports on two projects independently to completion' do
    a_csv = +"#,Subject,Tracker,Status,Priority\n"
    b_csv = +"#,Subject,Tracker,Status,Priority\n"
    8.times do |i|
      a_csv << "#{70_101 + i},A-#{i + 1},Defect,New,Critical\n"
      b_csv << "#{70_201 + i},B-#{i + 1},Defect,New,Critical\n"
    end
    @iip.update!(csv_data: a_csv)
    post :result, params: batch_run_params

    @other_project = create_other_project!
    other_iip = ImportInProgress.create!(user: @user, project: @other_project,
                                         csv_data: b_csv, created: DateTime.now,
                                         encoding: 'UTF-8', col_sep: ',', quote_char: '"')
    post :result, params: batch_run_params.merge(
      project_id: @other_project.identifier,
      import_timestamp: other_iip.created.strftime('%Y-%m-%d %H:%M:%S')
    )

    # Alternate the polling between the two projects until both finish
    # (each batch imports at most 5 rows, so each import needs two runs)
    10.times do
      break if @iip.reload.finished && other_iip.reload.finished

      [@project, @other_project].each do |project|
        post :run, params: { project_id: project.identifier }
      end
    end

    assert @iip.reload.finished, 'the first import must run to completion'
    assert other_iip.reload.finished, 'the second import must run to completion'
    assert_equal 8, @project.issues.where('subject LIKE ?', 'A-%').count
    assert_equal 8, @other_project.issues.where('subject LIKE ?', 'B-%').count
    assert_equal 0, @project.issues.where('subject LIKE ?', 'B-%').count,
                 'no row may leak into the other project'
    assert_equal 0, @other_project.issues.where('subject LIKE ?', 'A-%').count,
                 'no row may leak into the other project'
  end

  test 'should update only the matching issue when unique field is Subject and multiple open issues exist' do
    other1 = create_issue!(@project, @user, { subject: 'unrelated one' })
    other2 = create_issue!(@project, @user, { subject: 'unrelated two' })
    @iip.update!(csv_data: "Subject,Start date\nfoobar,2030-01-15\n")
    run_import_to_completion(build_params(update_issue: 'true', unique_field: 'Subject').tap { |params|
                               params[:fields_map]['Start date'] = 'standard_field-start_date'
                             })
    assert_response :success
    assert_equal Date.new(2030, 1, 15), @issue.reload.start_date
    assert_not_equal Date.new(2030, 1, 15), other1.reload.start_date
    assert_not_equal Date.new(2030, 1, 15), other2.reload.start_date
  end

  test 'should update only the issue with matching id when unique field is # and use_issue_id is off' do
    other = create_issue!(@project, @user, { subject: 'unrelated' })
    @iip.update!(csv_data: "#,Subject\n#{@issue.id},renamed by import\n")
    run_import_to_completion(build_params(update_issue: 'true'))
    assert_response :success
    assert_equal 'renamed by import', @issue.reload.subject
    assert_equal 'unrelated', other.reload.subject
  end

  test 'should not update an unrelated issue when the unique value matches nothing' do
    @iip.update!(csv_data: "Subject,Start date\nno such subject,2030-01-15\n")
    run_import_to_completion(build_params(update_issue: 'true', unique_field: 'Subject').tap { |params|
                               params[:fields_map]['Start date'] = 'standard_field-start_date'
                             })
    assert_response :success
    assert_equal 'foobar', @issue.reload.subject
    assert_not_equal Date.new(2030, 1, 15), @issue.start_date
    assert response.body.include?('no match for the value')
  end

  test 'should resolve parent by subject when multiple open issues exist' do
    create_issue!(@project, @user, { subject: 'unrelated one' })
    @iip.update!(csv_data: "Subject,Tracker,Status,Priority,Parent\nchild by subject,Defect,New,Critical,foobar\n")
    run_import_to_completion(build_params(unique_field: 'Subject'))
    assert_response :success
    child = Issue.find_by!(subject: 'child by subject')
    assert_equal @issue.id, child.parent_id
  end

  test 'should update the issue found by custom field unique value' do
    ref_field = IssueCustomField.create!(name: 'RefNo', field_format: 'string',
                                         is_filter: true, projects: [@project],
                                         trackers: [@tracker])
    @issue.reload
    @issue.custom_field_values = { ref_field.id => 'REF-1' }
    @issue.save!
    other = create_issue!(@project, @user, { subject: 'other with ref', tracker: @tracker }).reload
    other.custom_field_values = { ref_field.id => 'REF-2' }
    other.save!
    @iip.update!(csv_data: "RefNo,Subject,Tracker\nREF-2,renamed via cf,Defect\n")
    run_import_to_completion(build_params(update_issue: 'true', unique_field: 'RefNo').tap { |params|
                               params[:fields_map]['RefNo'] = 'custom_field-RefNo'
                             })
    assert_response :success
    assert_equal 'renamed via cf', other.reload.subject
    assert_equal 'foobar', @issue.reload.subject
  end

  test 'should fail the row with a clear error when unique field cannot be used for lookup' do
    create_issue!(@project, @user, { subject: 'unrelated one' })
    @iip.update!(csv_data: "Priority,Subject\nCritical,should not be applied\n")
    run_import_to_completion(build_params(update_issue: 'true', unique_field: 'Priority'))
    assert_response :success
    assert_equal 'foobar', @issue.reload.subject
    assert_nil Issue.find_by(subject: 'should not be applied')
    assert response.body.include?('cannot be used to find existing issues')
  end

  # --- Issues the user cannot view or edit cannot be updated or created ---
  test 'should NOT update an existing issue without edit permission' do
    login_member!([:import, :view_issues])
    @iip.update!(csv_data: "#,Subject\n#{@issue.id},imported\n")
    run_import_to_completion(build_params(update_issue: 'true', fields_map: update_fields_map))
    assert_response :success
    assert_equal 'foobar', @issue.reload.subject
    assert_equal 0, @issue.journals.count
    assert_equal [1, 0], @iip.reload.import_settings['counts'].values_at('skip_count', 'failed_count')
  end

  test 'should show the skipped row count on the result page' do
    login_member!([:import, :view_issues])
    @iip.update!(csv_data: "#,Subject\n#{@issue.id},imported\n")
    run_import_to_completion(build_params(update_issue: 'true', fields_map: update_fields_map))
    assert_select 'p', text: 'Skipped rows (1)'
  end

  test 'should NOT show the skipped row count when no row was skipped' do
    login_member!
    @iip.update!(csv_data: "#,Subject\n#{@issue.id},imported\n")
    run_import_to_completion(build_params(update_issue: 'true', fields_map: update_fields_map))
    assert_select 'p', text: /Skipped rows/, count: 0
  end

  test 'should update an existing issue with edit permission' do
    login_member!
    @iip.update!(csv_data: "#,Subject\n#{@issue.id},imported\n")
    run_import_to_completion(build_params(update_issue: 'true', fields_map: update_fields_map))
    assert_response :success
    assert_equal 'imported', @issue.reload.subject
  end

  test 'should NOT update an invisible issue in another project' do
    login_member!
    hidden = create_issue!(create_hidden_project!, @user, { subject: 'hidden' })
    @iip.update!(csv_data: "#,Subject\n#{hidden.id},imported\n")
    run_import_to_completion(build_params(update_issue: 'true', update_other_project: 'true',
                                          use_issue_id: 'true', fields_map: update_fields_map))
    assert_response :success
    assert_equal 'hidden', hidden.reload.subject
    assert_equal 0, hidden.journals.count
    assert_equal [0, 1, 0], @iip.reload.import_settings['counts'].values_at('skip_count', 'failed_count', 'update_count')
  end

  test 'should NOT update an invisible issue matched by subject' do
    login_member!
    @member_role.update!(issues_visibility: 'own')
    @iip.update!(csv_data: "Subject,Start date\nfoobar,2030-01-15\n")
    fields_map = { 'Subject' => 'standard_field-subject', 'Start date' => 'standard_field-start_date' }
    run_import_to_completion(build_params(update_issue: 'true', unique_field: 'Subject', fields_map: fields_map))
    assert_response :success
    assert_not_equal Date.new(2030, 1, 15), @issue.reload.start_date
    assert_equal 0, @issue.journals.count
  end

  test 'should NOT update a row that changes a workflow read-only field' do
    login_member!
    readonly!('subject')
    @iip.update!(csv_data: "#,Subject\n#{@issue.id},imported\n")
    run_import_to_completion(build_params(update_issue: 'true', fields_map: update_fields_map))
    assert_response :success
    assert_equal 'foobar', @issue.reload.subject
    assert_equal 0, @issue.journals.count
    assert_equal [1, 0, 0], @iip.reload.import_settings['counts'].values_at('skip_count', 'failed_count', 'update_count')
  end

  test 'should NOT update a row that changes a workflow read-only custom field' do
    login_member!
    cf = readonly_note_cf!
    @iip.update!(csv_data: "#,LockedNote\n#{@issue.id},changed\n")
    fields_map = { '#' => 'standard_field-id', 'LockedNote' => 'custom_field-LockedNote' }
    run_import_to_completion(build_params(update_issue: 'true', fields_map: fields_map))
    assert_response :success
    assert_predicate @issue.reload.custom_field_value(cf), :blank?
    assert_equal [1, 0, 0], @iip.reload.import_settings['counts'].values_at('skip_count', 'failed_count', 'update_count')
  end

  test 'should NOT update a row that changes to a status not allowed by workflow' do
    login_member!
    IssueStatus.find_or_create_by!(name: 'Resolved')
    @iip.update!(csv_data: "#,Status\n#{@issue.id},Resolved\n")
    run_import_to_completion(build_params(update_issue: 'true', fields_map: status_fields_map))
    assert_response :success
    assert_equal 'New', @issue.reload.status.name
    assert_equal 0, @issue.journals.count
    assert_equal [1, 0, 0], @iip.reload.import_settings['counts'].values_at('skip_count', 'failed_count', 'update_count')
  end

  test 'should NOT carry the status of a skipped row over to a later row for the same issue' do
    login_member!
    IssueStatus.find_or_create_by!(name: 'Resolved')
    @iip.update!(csv_data: "#,Subject,Status\n#{@issue.id},s1,\n#{@issue.id},s2,Resolved\n#{@issue.id},s3,\n")
    run_import_to_completion(build_params(update_issue: 'true',
                                          fields_map: update_fields_map.merge('Status' => 'standard_field-status')))
    assert_response :success
    assert_equal %w[s3 New], [@issue.reload.subject, @issue.status.name]
  end

  test 'should update to a status allowed by workflow' do
    login_member!
    resolved = IssueStatus.find_or_create_by!(name: 'Resolved')
    WorkflowTransition.create!(role_id: @member_role.id, tracker_id: @tracker.id,
                               old_status_id: @issue.status_id, new_status_id: resolved.id)
    @iip.update!(csv_data: "#,Status\n#{@issue.id},Resolved\n")
    run_import_to_completion(build_params(update_issue: 'true', fields_map: status_fields_map))
    assert_response :success
    assert_equal 'Resolved', @issue.reload.status.name
  end

  test 'should NOT set an invisible issue as parent' do
    Setting.stubs(:cross_project_subtasks).returns('system')
    login_member!([:import, :view_issues, :add_issues, :manage_subtasks])
    hidden_parent = create_issue!(create_hidden_project!, @user, { subject: 'hidden parent' })
    @iip.update!(csv_data: "#,Subject,Tracker,Status,Priority,Parent\n" \
                           ",child issue,Defect,New,Critical,#{hidden_parent.id}\n")
    run_import_to_completion(build_params(use_issue_id: 'true', fields_map: create_fields_map))
    assert_response :success
    assert_nil Issue.find_by!(subject: 'child issue').parent_id
  end

  test 'should NOT create a row whose project column names a project without add permission' do
    login_member!([:import, :view_issues, :add_issues])
    hidden = create_hidden_project!
    @iip.update!(csv_data: "Subject,Tracker,Status,Priority,Project\nplanted,Defect,New,Critical,#{hidden.name}\n")
    run_import_to_completion(build_params(unique_field: 'Subject', fields_map: create_fields_map))
    assert_response :success
    assert_nil Issue.find_by(subject: 'planted')
    assert_equal 1, @iip.reload.import_settings['counts']['failed_count']
  end

  test 'should create a row whose project column names a project with add permission' do
    user = login_member!([:import, :view_issues, :add_issues])
    hidden = create_hidden_project!
    Member.create!(principal: user, project: hidden, roles: [@member_role])
    @iip.update!(csv_data: "Subject,Tracker,Status,Priority,Project\nplanted,Defect,New,Critical,#{hidden.name}\n")
    run_import_to_completion(build_params(unique_field: 'Subject', fields_map: create_fields_map))
    assert_response :success
    assert_equal hidden.id, Issue.find_by!(subject: 'planted').project_id
  end

  test 'should update another project issue via its project column with edit permission only' do
    user = login_member!
    other = create_hidden_project!
    Member.create!(principal: user, project: other, roles: [@member_role])
    issue = create_issue!(other, @user, { subject: 'other issue' })
    @iip.update!(csv_data: "#,Subject,Project\n#{issue.id},imported,#{other.name}\n")
    run_import_to_completion(build_params(update_issue: 'true', update_other_project: 'true', use_issue_id: 'true',
                                          fields_map: update_fields_map.merge('Project' => 'standard_field-project')))
    assert_response :success
    assert_equal 'imported', issue.reload.subject
  end

  test 'should NOT update via a project column naming a project without edit permission' do
    login_member!
    hidden = create_hidden_project!
    @iip.update!(csv_data: "#,Subject,Category,Project\n#{@issue.id},imported,planted,#{hidden.name}\n")
    fields_map = update_fields_map.merge('Category' => 'standard_field-category', 'Project' => 'standard_field-project')
    run_import_to_completion(build_params(update_issue: 'true', use_issue_id: 'true', add_categories: 'true',
                                          fields_map: fields_map))
    assert_response :success
    assert_equal 'foobar', @issue.reload.subject
    assert_empty hidden.issue_categories
    assert_equal 1, @iip.reload.import_settings['counts']['failed_count']
  end

  test 'should NOT update a row that changes a workflow read-only parent' do
    login_member!([:import, :view_issues, :edit_issues, :manage_subtasks])
    parent = create_issue!(@project, @user, { subject: 'parent issue' })
    readonly!('parent_issue_id')
    @iip.update!(csv_data: "#,Parent\n#{@issue.id},#{parent.id}\n")
    run_import_to_completion(build_params(update_issue: 'true', use_issue_id: 'true', fields_map: parent_fields_map))
    assert_response :success
    assert_nil @issue.reload.parent_id
    assert_equal [1, 0, 0], @iip.reload.import_settings['counts'].values_at('skip_count', 'failed_count', 'update_count')
  end

  test 'should update other fields when the read-only custom field cell is blank' do
    login_member!
    cf = readonly_note_cf!
    @iip.update!(csv_data: "#,Subject,LockedNote\n#{@issue.id},imported,\n")
    fields_map = update_fields_map.merge('LockedNote' => 'custom_field-LockedNote')
    run_import_to_completion(build_params(update_issue: 'true', fields_map: fields_map))
    assert_response :success
    assert_equal 'imported', @issue.reload.subject
  end

  test 'should NOT add watchers from a skipped row' do
    user = login_member!([:import, :view_issues, :edit_issues, :add_issue_watchers])
    readonly!('subject')
    @iip.update!(csv_data: "#,Subject,Watchers\n#{@issue.id},imported,carol\n")
    fields_map = update_fields_map.merge('Watchers' => 'standard_field-watchers')
    run_import_to_completion(build_params(update_issue: 'true', fields_map: fields_map))
    assert_response :success
    assert_not_includes @issue.reload.watcher_users, user
  end

  test 'should NOT update an invisible issue matched by id' do
    login_member!
    @member_role.update!(issues_visibility: 'own')
    @iip.update!(csv_data: "#,Subject\n#{@issue.id},imported\n")
    run_import_to_completion(build_params(update_issue: 'true', use_issue_id: 'true', fields_map: update_fields_map))
    assert_response :success
    assert_equal 'foobar', @issue.reload.subject
    assert_equal 0, @issue.journals.count
  end

  test 'should NOT change a read-only parent to an issue in a later CSV row' do
    login_member!([:import, :view_issues, :edit_issues, :manage_subtasks])
    parent = create_issue!(@project, @user, { subject: 'parent issue' })
    readonly!('parent_issue_id')
    @iip.update!(csv_data: "#,Subject,Parent\n#{@issue.id},imported,#{parent.id}\n#{parent.id},parent issue,\n")
    run_import_to_completion(build_params(update_issue: 'true', fields_map: parent_fields_map.merge(update_fields_map)))
    assert_response :success
    assert_equal [nil, 'foobar'], [@issue.reload.parent_id, @issue.subject]
  end

  test 'should update without warning when the row names the current parent that is no longer visible' do
    Setting.stubs(:cross_project_subtasks).returns('system')
    hidden_parent = create_issue!(create_hidden_project!, @user, { subject: 'hidden parent' })
    @issue.reload.update!(parent_issue_id: hidden_parent.id)
    login_member!([:import, :view_issues, :edit_issues, :manage_subtasks])
    @iip.update!(csv_data: "#,Subject,Parent\n#{@issue.id},imported,#{hidden_parent.id}\n")
    fields_map = parent_fields_map.merge(update_fields_map)
    run_import_to_completion(build_params(update_issue: 'true', use_issue_id: 'true', fields_map: fields_map))
    assert_response :success
    assert_equal ['imported', hidden_parent.id], [@issue.reload.subject, @issue.parent_id]
    assert_empty @iip.reload.import_settings['messages']
  end

  test 'should update other fields when a read-only numeric custom field differs only in format' do
    login_member!
    cf = IssueCustomField.create!(name: 'LockedRate', field_format: 'float',
                                  projects: [@project], trackers: [@tracker])
    @issue.reload.update!(custom_field_values: { cf.id.to_s => '1.5' })
    readonly!(cf.id.to_s)
    @iip.update!(csv_data: "#,Subject,LockedRate\n#{@issue.id},imported,1.50\n")
    fields_map = update_fields_map.merge('LockedRate' => 'custom_field-LockedRate')
    run_import_to_completion(build_params(update_issue: 'true', fields_map: fields_map))
    assert_response :success
    assert_equal 'imported', @issue.reload.subject
    assert_equal '1.5', @issue.custom_field_value(cf)
  end

  test 'should NOT carry changes of a failed row over to the next row for the same issue' do
    login_member!
    IssueStatus.find_or_create_by!(name: 'Resolved')
    @iip.update!(csv_data: "#,Subject,Status,Start date\n#{@issue.id},s1,,\n" \
                           "#{@issue.id},s2,Resolved,notadate\n#{@issue.id},s3,,\n")
    fields_map = update_fields_map.merge('Status' => 'standard_field-status', 'Start date' => 'standard_field-start_date')
    run_import_to_completion(build_params(update_issue: 'true', fields_map: fields_map))
    assert_response :success
    assert_equal %w[s3 New], [@issue.reload.subject, @issue.status.name]
  end

  test 'should skip a row that puts the current value into a hidden custom field' do
    cf = create_hidden_cf!
    @issue.reload.update!(custom_field_values: { cf.id.to_s => 'secret' })
    login_member!
    @iip.update!(csv_data: "#,Subject,SecretNote\n#{@issue.id},imported,secret\n")
    run_import_to_completion(build_params(update_issue: 'true', fields_map: hidden_cf_fields_map))
    assert_response :success
    assert_equal 'foobar', @issue.reload.subject
    assert_equal [1, 0, 0], @iip.reload.import_settings['counts'].values_at('skip_count', 'failed_count', 'update_count')
  end

  test 'should update other fields without clearing a hidden custom field when its cell is blank' do
    cf = create_hidden_cf!
    @issue.reload.update!(custom_field_values: { cf.id.to_s => 'secret' })
    login_member!
    @iip.update!(csv_data: "#,Subject,SecretNote\n#{@issue.id},imported,\n")
    run_import_to_completion(build_params(update_issue: 'true', fields_map: hidden_cf_fields_map))
    assert_response :success
    assert_equal %w[imported secret], [@issue.reload.subject, @issue.custom_field_value(cf)]
  end

  test 'should update other fields when a read-only empty description cell is blank' do
    # update_column saves an empty string as nil, so write the empty string directly
    Issue.where(id: @issue.id).update_all(description: '')
    login_member!
    readonly!('description')
    @iip.update!(csv_data: "#,Subject,Description\n#{@issue.id},imported,\n")
    run_import_to_completion(build_params(update_issue: 'true',
                                          fields_map: update_fields_map.merge('Description' => 'standard_field-description')))
    assert_response :success
    assert_equal 'imported', @issue.reload.subject
  end

  test 'should update other fields when the row names the current read-only parent with a # prefix' do
    parent = create_issue!(@project, @user, { subject: 'parent issue' })
    @issue.reload.update!(parent_issue_id: parent.id)
    login_member!
    readonly!('parent_issue_id')
    @iip.update!(csv_data: "#,Subject,Parent\n#{@issue.id},imported,##{parent.id}\n")
    run_import_to_completion(build_params(update_issue: 'true', fields_map: parent_fields_map.merge(update_fields_map)))
    assert_response :success
    assert_equal [parent.id, 'imported'], [@issue.reload.parent_id, @issue.subject]
  end

  test 'should NOT set a parent given in a skipped row when a later row is saved' do
    login_member!([:import, :view_issues, :edit_issues, :manage_subtasks])
    IssueStatus.find_or_create_by!(name: 'Resolved')
    parent = create_issue!(@project, @user, { subject: 'parent issue' })
    @iip.update!(csv_data: "#,Subject,Status,Parent\n#{@issue.id},s1,,\n#{@issue.id},s2,Resolved,#{parent.id}\n#{parent.id},p2,,\n")
    fields_map = update_fields_map.merge(parent_fields_map, 'Status' => 'standard_field-status')
    run_import_to_completion(build_params(update_issue: 'true', fields_map: fields_map))
    assert_response :success
    assert_equal [nil, 's1', 'p2'], [@issue.reload.parent_id, @issue.subject, parent.reload.subject]
  end

  test 'should NOT set a read-only parent given in an invalid row when a later row is saved' do
    login_member!([:import, :view_issues, :edit_issues, :manage_subtasks])
    readonly!('parent_issue_id')
    parent = create_issue!(@project, @user, { subject: 'parent issue' })
    @iip.update!(csv_data: "#,Subject,Parent,Start,Due\n#{@issue.id},s1,,,\n" \
                           "#{@issue.id},s2,#{parent.id},2026-12-10,2026-12-01\n#{parent.id},p2,,,\n")
    fields_map = update_fields_map.merge(parent_fields_map, 'Start' => 'standard_field-start_date',
                                         'Due' => 'standard_field-due_date')
    run_import_to_completion(build_params(update_issue: 'true', fields_map: fields_map))
    assert_response :success
    assert_equal [nil, 's1', 'p2'], [@issue.reload.parent_id, @issue.subject, parent.reload.subject]
  end

  test 'should NOT set a read-only parent given in a row that failed on a bad value when a later row is saved' do
    login_member!([:import, :view_issues, :edit_issues, :manage_subtasks])
    readonly!('parent_issue_id')
    @tracker.custom_fields << create_date_custom_field!('LockedDate', @project)
    parent = create_issue!(@project, @user, { subject: 'parent issue' })
    @iip.update!(csv_data: "#,Subject,Parent,LockedDate\n#{@issue.id},s1,,\n" \
                           "#{@issue.id},s2,#{parent.id},notadate\n#{parent.id},p2,,\n")
    fields_map = update_fields_map.merge(parent_fields_map, 'LockedDate' => 'custom_field-LockedDate')
    run_import_to_completion(build_params(update_issue: 'true', fields_map: fields_map))
    assert_response :success
    assert_equal [nil, 's1', 'p2'], [@issue.reload.parent_id, @issue.subject, parent.reload.subject]
  end

  test 'should NOT update a hidden custom field even without workflow rules' do
    login_member!
    cf = create_hidden_cf!
    @iip.update!(csv_data: "#,SecretNote\n#{@issue.id},changed\n")
    fields_map = { '#' => 'standard_field-id', 'SecretNote' => 'custom_field-SecretNote' }
    run_import_to_completion(build_params(update_issue: 'true', fields_map: fields_map))
    assert_response :success
    assert_predicate @issue.reload.custom_field_value(cf), :blank?
  end

  test 'should NOT change the tracker when it is read-only for the current tracker' do
    login_member!
    create_feature_tracker!(@issue.status)
    readonly!('tracker_id')
    @iip.update!(csv_data: "#,Tracker\n#{@issue.id},FeatureTracker\n")
    run_import_to_completion(build_params(update_issue: 'true', fields_map: tracker_fields_map))
    assert_response :success
    assert_equal @tracker, @issue.reload.tracker
  end

  test 'should NOT add watchers from a violating row that is also invalid' do
    user = login_member!([:import, :view_issues, :edit_issues, :add_issue_watchers])
    readonly!('subject')
    @iip.update!(csv_data: "#,Subject,Due date,Watchers\n#{@issue.id},imported,2000-01-01,carol\n")
    fields_map = update_fields_map.merge('Due date' => 'standard_field-due_date',
                                         'Watchers' => 'standard_field-watchers')
    run_import_to_completion(build_params(update_issue: 'true', fields_map: fields_map))
    assert_response :success
    assert_not_includes @issue.reload.watcher_users, user
    assert_equal 1, @iip.reload.import_settings['counts']['failed_count']
  end

  test 'should NOT count rows skipped by workflow in the affected projects' do
    login_member!
    readonly!('subject')
    unchanged = create_issue!(@project, @user, { subject: 'unchanged issue' })
    @iip.update!(csv_data: "#,Subject\n#{@issue.id},imported\n#{unchanged.id},unchanged issue\n")
    run_import_to_completion(build_params(update_issue: 'true', fields_map: update_fields_map))
    assert_response :success
    assert_equal({ @project.name => 1 }, @iip.reload.import_settings['affect_projects_issues'])
  end

  test 'should change the tracker when it is read-only only for the new tracker' do
    login_member!
    other_tracker = create_feature_tracker!(@issue.status)
    readonly!('tracker_id', tracker: other_tracker)
    @iip.update!(csv_data: "#,Tracker\n#{@issue.id},FeatureTracker\n")
    run_import_to_completion(build_params(update_issue: 'true', fields_map: tracker_fields_map))
    assert_response :success
    assert_equal other_tracker, @issue.reload.tracker
  end

  test 'should NOT check the transition of a status changed by a tracker change without a status column' do
    login_member!
    assigned = IssueStatus.find_or_create_by!(name: 'AssignedStatus')
    other_tracker = create_feature_tracker!(assigned)
    @iip.update!(csv_data: "#,Tracker\n#{@issue.id},FeatureTracker\n")
    run_import_to_completion(build_params(update_issue: 'true', fields_map: tracker_fields_map))
    assert_response :success
    assert_equal [other_tracker, assigned], [@issue.reload.tracker, @issue.status]
  end

  protected

  # Helpers for importing as a non-admin member
  test 'should NOT update an issue that an earlier row made invisible' do
    user = login_member!
    @member_role.update!(issues_visibility: 'own')
    @issue.reload.update!(assigned_to: user)
    @iip.update!(csv_data: "#,Subject,Assignee\n#{@issue.id},s1,bob\n#{@issue.id},s2,bob\n")
    fields_map = update_fields_map.merge('Assignee' => 'standard_field-assigned_to')
    run_import_to_completion(build_params(update_issue: 'true', fields_map: fields_map))
    assert_response :success
    assert_equal %w[s1 bob], [@issue.reload.subject, @issue.assigned_to.login]
  end

  test 'should NOT set a parent given in a row that failed validation when a later row is saved' do
    login_member!([:import, :view_issues, :edit_issues, :manage_subtasks])
    parent = create_issue!(@project, @user, { subject: 'parent issue' })
    @iip.update!(csv_data: "#,Subject,Parent,Start,Due\n#{@issue.id},s1,,,\n" \
                           "#{@issue.id},s2,#{parent.id},2026-12-10,2026-12-01\n#{parent.id},p2,,,\n")
    fields_map = update_fields_map.merge(parent_fields_map, 'Start' => 'standard_field-start_date',
                                         'Due' => 'standard_field-due_date')
    run_import_to_completion(build_params(update_issue: 'true', fields_map: fields_map))
    assert_response :success
    assert_equal [nil, 's1', 'p2'], [@issue.reload.parent_id, @issue.subject, parent.reload.subject]
  end

  test 'should NOT update a row whose author column names another user when not admin' do
    login_member!
    @iip.update!(csv_data: "#,Subject,Author\n#{@issue.id},imported,bob\n")
    fields_map = update_fields_map.merge('Author' => 'standard_field-author')
    run_import_to_completion(build_params(update_issue: 'true', fields_map: fields_map))
    assert_response :success
    assert_equal ['foobar', 0], [@issue.reload.subject, @issue.journals.count]
    assert_includes response.body, 'only administrators can set the author'
  end

  test 'should NOT create an issue whose author column names another user when not admin' do
    login_member!([:import, :view_issues, :add_issues])
    @iip.update!(csv_data: "#,Subject,Tracker,Author\n1,created,Defect,bob\n")
    fields_map = update_fields_map.merge('Tracker' => 'standard_field-tracker', 'Author' => 'standard_field-author')
    assert_no_difference('Issue.count') do
      run_import_to_completion(build_params(fields_map: fields_map))
    end
    assert_response :success
  end

  test 'should update a row whose author column names the importing user when not admin' do
    login_member!
    @iip.update!(csv_data: "#,Subject,Author\n#{@issue.id},imported,carol\n")
    fields_map = update_fields_map.merge('Author' => 'standard_field-author')
    run_import_to_completion(build_params(update_issue: 'true', fields_map: fields_map))
    assert_response :success
    assert_equal %w[imported carol], [@issue.reload.subject, @issue.journals.last.user.login]
  end

  test 'should record the author column as the journal user for an admin' do
    @iip.update!(csv_data: "#,Subject,Author\n#{@issue.id},imported,alice\n")
    fields_map = update_fields_map.merge('Author' => 'standard_field-author')
    run_import_to_completion(build_params(update_issue: 'true', fields_map: fields_map))
    assert_response :success
    assert_equal %w[imported alice], [@issue.reload.subject, @issue.journals.last.user.login]
  end

  def create_hidden_cf!
    other_role = Role.create!(name: 'other role')
    IssueCustomField.create!(name: 'SecretNote', field_format: 'string', visible: false,
                             role_ids: [other_role.id], projects: [@project], trackers: [@tracker])
  end

  def hidden_cf_fields_map
    update_fields_map.merge('SecretNote' => 'custom_field-SecretNote')
  end

  def readonly_note_cf!
    cf = IssueCustomField.create!(name: 'LockedNote', field_format: 'string',
                                  projects: [@project], trackers: [@tracker])
    readonly!(cf.id.to_s)
    cf
  end

  def login_member!(permissions = [:import, :view_issues, :edit_issues])
    @member_role = Role.create!(name: 'member role', permissions: permissions)
    user = User.new(firstname: 'Carol', lastname: 'Member', mail: 'carol@example.com')
    user.login = 'carol'
    user.save!
    Member.create!(principal: user, project: @project, roles: [@member_role])
    user.reload
    User.stubs(:current).returns(user)
    @iip = create_iip_for_multivalues!(user, @project)
    user
  end

  def create_hidden_project!
    Project.create!(name: 'hidden project', identifier: 'importer_hidden_project', is_public: false,
                    trackers: [@tracker])
  end

  def readonly!(field_name, tracker: @tracker)
    WorkflowPermission.create!(role: @member_role, tracker: tracker, old_status: @issue.status,
                               field_name: field_name, rule: 'readonly')
  end

  def create_feature_tracker!(default_status)
    tracker = Tracker.create!(name: 'FeatureTracker', default_status: default_status)
    @project.trackers << tracker
    tracker
  end

  def tracker_fields_map
    { '#' => 'standard_field-id', 'Tracker' => 'standard_field-tracker' }
  end

  def parent_fields_map
    { '#' => 'standard_field-id', 'Parent' => 'standard_field-parent_issue' }
  end

  def update_fields_map
    { '#' => 'standard_field-id', 'Subject' => 'standard_field-subject' }
  end

  def status_fields_map
    { '#' => 'standard_field-id', 'Status' => 'standard_field-status' }
  end

  def create_fields_map
    { '#' => 'standard_field-id', 'Subject' => 'standard_field-subject', 'Tracker' => 'standard_field-tracker',
      'Status' => 'standard_field-status', 'Priority' => 'standard_field-priority',
      'Parent' => 'standard_field-parent_issue', 'Project' => 'standard_field-project' }
  end

  # A second project the import was NOT started on, fully able to receive
  # imported issues (importer module enabled, same tracker), so the
  # cross-project tests fail loudly if rows leak into it.
  def create_other_project!
    project = Project.create! name: 'other', identifier: 'importer_other_project'
    project.trackers << @tracker unless project.trackers.include?(@tracker)
    project.save!
    project.enable_module!(:importer)
    project
  end

  def cross_project_csv
    "#,Subject,Tracker,Status,Priority\n" \
      "1,Cross One,Defect,New,Critical\n" \
      "2,Cross Two,Defect,New,Critical\n" \
      "3,Cross Three,Defect,New,Critical\n"
  end

  # Uploads csv_data to the project's match action, as the import form does.
  def post_match!(project, csv_data)
    file = Tempfile.new(['test', '.csv'])
    file.write(csv_data)
    file.rewind
    post :match, params: {
      project_id: project.identifier,
      file: Rack::Test::UploadedFile.new(file.path, 'text/csv'),
      wrapper: '"',
      splitter: ',',
      encoding: 'UTF-8'
    }
  ensure
    file.close
    file.unlink
  end

  # Drives the batched import flow to completion: POST :result stores the
  # settings, then POST :run is repeated until it redirects to the result
  # page, which is finally fetched so callers can assert on the report.
  # Falls through when POST :result did not start an import (validation
  # errors keep the legacy render-with-flash behavior).
  def run_import_to_completion(params)
    post :result, params: params
    return unless response.redirect_url&.include?('/importer/run')

    40.times do
      post :run, params: { project_id: params[:project_id] }
      unless response.redirect_url&.include?('/importer/run')
        get :result, params: { project_id: params[:project_id] }
        return
      end
    end
    flunk 'import did not finish within 40 run requests'
  end

  def batch_run_params(with_parent: false, extra_fields: {}, extra: {})
    fields_map = {
      '#' => 'standard_field-id',
      'Subject' => 'standard_field-subject',
      'Tracker' => 'standard_field-tracker',
      'Status' => 'standard_field-status',
      'Priority' => 'standard_field-priority'
    }
    fields_map['Parent'] = 'standard_field-parent_issue' if with_parent
    fields_map.merge!(extra_fields)
    {
      import_timestamp: @iip.reload.created.strftime('%Y-%m-%d %H:%M:%S'),
      unique_field: '#',
      project_id: @project.identifier,
      fields_map: fields_map
    }.merge(extra)
  end

  def build_params(opts = {})
    @iip.reload
    opts.reverse_merge(
      import_timestamp: @iip.created.strftime('%Y-%m-%d %H:%M:%S'),
      unique_field: '#',
      project_id: @project.identifier,
      fields_map: {
        '#' => 'standard_field-id',
        'Subject' => 'standard_field-subject',
        'Tags' => 'custom_field-Tags',
        'Affected versions' => 'custom_field-Affected versions',
        'Priority' => 'standard_field-priority',
        'Tracker' => 'standard_field-tracker',
        'Status' => 'standard_field-status',
        'Watchers' => 'standard_field-watchers',
        'Parent' => 'standard_field-parent_issue',
        'Area' => 'custom_field-Area'
      }
    )
  end

  def issue_has_all_these_multival_versions?(issue, version_names)
    find_version_ids(version_names).all? do |version_to_find|
      versions_for(issue).include?(version_to_find)
    end
  end

  def issue_has_none_of_these_multival_versions?(issue, version_names)
    find_version_ids(version_names).none? do |version_to_find|
      versions_for(issue).include?(version_to_find)
    end
  end

  def issue_has_none_of_these_watchers?(issue, watchers)
    watchers.none? do |watcher|
      issue.watcher_users.include?(watcher)
    end
  end

  def issue_has_all_of_these_watchers?(issue, watchers)
    watchers.all? do |watcher|
      issue.watcher_users.include?(watcher)
    end
  end

  def find_version_ids(version_names)
    version_names.map do |name|
      Version.find_by_name!(name).id.to_s
    end
  end

  def versions_for(issue)
    versions_field = CustomField.find_by_name! 'Affected versions'
    value_objs = issue.custom_values.where(custom_field_id: versions_field.id)
    values = value_objs.map(&:value)
  end

  def issue_has_all_these_multifield_vals?(issue, vals_to_find)
    vals_to_find.all? do |val_to_find|
      multifield_vals_for(issue).include?(val_to_find)
    end
  end

  def issue_has_none_of_these_multifield_vals?(issue, vals_to_find)
    vals_to_find.none? do |val_to_find|
      multifield_vals_for(issue).include?(val_to_find)
    end
  end

  def multifield_vals_for(issue)
    multival_field = CustomField.find_by_name! 'Tags'
    value_objs = issue.custom_values.where(custom_field_id: multival_field.id)
    values = value_objs.map(&:value)
  end

  def keyval_vals_for(issue)
    keyval_field = CustomField.find_by_name! 'Area'
    value_objs = issue.custom_values.where(custom_field_id: keyval_field.id)
    value_objs.map { |value_obj| keyval_field.enumerations.find(value_obj.value).name }
  end

  def create_user!(role, project)
    user = User.new admin: true,
                    login: 'bob',
                    firstname: 'Bob',
                    lastname: 'Loblaw',
                    mail: 'bob.loblaw@example.com'
    user.login = 'bob'
    sponsor = User.new admin: true,
                       firstname: 'A',
                       lastname: 'H',
                       mail: 'a@example.com'
    sponsor.login = 'alice'

    membership = user.memberships.build(project: project)
    membership.roles << role
    membership.principal = user

    membership = sponsor.memberships.build(project: project)
    membership.roles << role
    membership.principal = sponsor
    sponsor.save!
    user.pref.auto_watch_on = nil if Redmine::VERSION.to_s.to_f >= 5.1
    user.save!
    user
  end

  def create_iip_for_multivalues!(user, project)
    create_iip!('CustomFieldMultiValues', user, project)
  end

  def create_iip!(filename, user, project)
    iip = ImportInProgress.new
    iip.user = user
    iip.project = project
    iip.csv_data = get_csv(filename)
    # iip.created = DateTime.new(2001,2,3,4,5,6,'+7')
    iip.created = DateTime.now
    iip.encoding = 'UTF-8'
    iip.col_sep = ','
    iip.quote_char = '"'
    iip.save!
    iip
  end

  def create_issue!(project, author, options = {})
    issue = Issue.new
    issue.id = options[:id]
    issue.parent_id = options[:parent_id]
    issue.project = project
    issue.subject = options[:subject] || 'foobar'
    issue.priority = IssuePriority.find_or_create_by!(name: 'Critical')
    issue.tracker = options[:tracker] || project.trackers.first
    issue.author = author
    issue.status = options[:status] || IssueStatus.find_or_create_by!(name: 'New')
    issue.start_date = author.today
    issue.save!
    issue
  end

  def create_custom_fields!(issue)
    versions_field = create_multivalue_field!('Affected versions',
                                              'version',
                                              issue.project)
    multival_field = create_multivalue_field!('Tags',
                                              'list',
                                              issue.project,
                                              %w[tag1 tag2])
    keyval_field = create_enumeration_field!('Area',
                                             issue.project,
                                             %w[Tokyo Osaka])
    issue.tracker.custom_fields << versions_field
    issue.tracker.custom_fields << multival_field
    issue.tracker.custom_fields << keyval_field
    issue.tracker.save!
  end

  def create_multivalue_field!(name, format, project, possible_vals = [])
    field = IssueCustomField.new name: name, multiple: true
    field.field_format = format
    field.projects << project
    field.possible_values = possible_vals if possible_vals
    field.save!
    field
  end

  def create_enumeration_field!(name, project, enumerations)
    field = IssueCustomField.new name: name, multiple: true, field_format: 'enumeration'
    field.projects << project
    field.save!
    enumerations.each.with_index(1) do |name, position|
      CustomFieldEnumeration.create!(name: name, custom_field_id: field.id, active: true, position: position)
    end
    field
  end

  def create_versions!(project)
    project.versions.create! name: 'Admin', status: 'open'
    project.versions.create! name: '2013-09-25', status: 'open'
  end

  def create_date_custom_field!(name, project)
    field = IssueCustomField.new name: name, multiple: false
    field.field_format = 'date'
    field.projects << project
    field.save!
    field
  end

  def get_csv(filename)
    File.read(File.expand_path("../../samples/#{filename}.csv", __FILE__))
  end
end
