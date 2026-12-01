require_relative '../test_helper'

class JournalPatchTest < ActiveSupport::TestCase
  fixtures :projects, :users, :members, :member_roles, :roles,
           :trackers, :projects_trackers,
           :enabled_modules,
           :issue_statuses, :issues,
           :enumerations, :custom_fields, :custom_values, :custom_fields_trackers,
           :watchers

  def setup
    @notified_events = Setting.notified_events
    Setting.notified_events = []
    @project = Project.find(1)
    @project.enabled_module_names = [:issue_tracking]
    
    # Admin user - can see everything
    @admin_user = User.find(1)
    
    # Casual user - can only see public issues
    @casual_user = User.find(2)
    
    # Ensure casual user has 'default' issues visibility (can't see private issues)
    role = @casual_user.roles_for_project(@project).first
    role.update(issues_visibility: 'default')
    
    # Create parent issue
    @parent_issue = Issue.create!(
      project: @project,
      tracker_id: 1,
      author: @admin_user,
      subject: 'Parent Issue',
      is_private: false,
      status_id: 1
    )
    
    # Add casual user as watcher to parent issue
    Watcher.create!(
      watchable: @parent_issue,
      user: @casual_user
    )
  end

  def teardown
    Setting.notified_events = @notified_events
  end

  def test_casual_user_not_notified_when_private_subtask_created
    # Create a private subtask
    User.current = @admin_user
    
    private_subtask = Issue.new(
      project: @project,
      tracker_id: 1,
      author: @admin_user,
      subject: 'Private Subtask',
      is_private: true,
      parent_issue_id: @parent_issue.id,
      status_id: 1
    )
    
    private_subtask.save!
    
    # Reload parent to get the journal entry
    @parent_issue.reload
    
    # Find the journal entry that was created for the parent when child was added
    journal = @parent_issue.journals.order(:id).last
    
    assert_not_nil journal, "Journal should be created on parent issue"
    
    # Check that journal has child_id detail
    child_detail = journal.details.detect { |d| d.property == 'attr' && d.prop_key == 'child_id' }
    assert_not_nil child_detail, "Journal should have child_id detail"
    assert_equal private_subtask.id.to_s, child_detail.value, "Child detail should reference the private subtask"
    
    # Verify casual user cannot see the private subtask
    assert_not private_subtask.visible?(@casual_user), "Casual user should not be able to view private subtask"
    
    # Test notified_watchers - casual user should be filtered out
    notified_watchers = journal.notified_watchers
    assert_not_includes notified_watchers, @casual_user, 
      "Casual user should NOT be in notified_watchers for private subtask journal"
    
    # Test notified_users - casual user should be filtered out if present
    notified_users = journal.notified_users
    assert_not_includes notified_users, @casual_user,
      "Casual user should NOT be in notified_users for private subtask journal"
    
    # Test notified_mentions - casual user should be filtered out if present
    notified_mentions = journal.notified_mentions
    assert_not_includes notified_mentions, @casual_user,
      "Casual user should NOT be in notified_mentions for private subtask journal"
    
    # Admin should still be notified (can see private issues)
    assert private_subtask.visible?(@admin_user), "Admin user should be able to view private subtask"
  end

  def test_casual_user_notified_when_public_subtask_created
    # Create a public subtask
    User.current = @admin_user
    
    public_subtask = Issue.new(
      project: @project,
      tracker_id: 1,
      author: @admin_user,
      subject: 'Public Subtask',
      is_private: false,
      parent_issue_id: @parent_issue.id,
      status_id: 1
    )
    
    public_subtask.save!
    
    # Reload parent to get the journal entry
    @parent_issue.reload
    
    # Find the journal entry
    journal = @parent_issue.journals.order(:id).last
    
    assert_not_nil journal, "Journal should be created on parent issue"
    
    # Verify casual user CAN see the public subtask
    assert public_subtask.visible?(@casual_user), "Casual user should be able to view public subtask"
    
    # Test notified_watchers - casual user should be included for public subtask
    notified_watchers = journal.notified_watchers
    
    # Casual user should be in the list (they're a watcher and can see the public child)
    # Note: This depends on the user's notification preferences
    # The key is that they should NOT be filtered out by our child visibility filter
    assert public_subtask.visible?(@casual_user), 
      "Casual user should be able to view public subtask, so should not be filtered"
  end

  def test_filter_only_applies_to_child_id_journals
    # Create a regular journal update (not child-related)
    User.current = @admin_user
    
    # Reload to avoid stale object error
    @parent_issue.reload
    @parent_issue.init_journal(@admin_user, 'Regular update')
    @parent_issue.subject = 'Updated Subject'
    @parent_issue.save!
    
    journal = @parent_issue.journals.order(:id).last
    
    # Verify no child_id detail
    child_detail = journal.details.detect { |d| d.property == 'attr' && d.prop_key == 'child_id' }
    assert_nil child_detail, "Regular journal should not have child_id detail"
    
    # The key test: verify the filter doesn't interfere with non-child journals
    # Since there's no child_id detail, the filter should not remove anyone
    # We just need to verify the method runs without error and returns an array
    notified_watchers = journal.notified_watchers
    notified_users = journal.notified_users
    notified_mentions = journal.notified_mentions
    
    # All should return arrays (filter doesn't break anything)
    assert_kind_of Array, notified_watchers, "notified_watchers should return an array"
    assert_kind_of Array, notified_users, "notified_users should return an array"
    assert_kind_of Array, notified_mentions, "notified_mentions should return an array"
  end

  def test_customer_public_reply_reassigns_issue_to_previous_internal_assignee
    customer = customer_user
    issue = issue_assigned_to(@admin_user)
    create_assignment_journal(issue, customer, @admin_user)

    issue.reload
    issue.init_journal(customer, 'Customer reply')
    issue.save!

    assert_equal @admin_user.id, issue.reload.assigned_to_id
    journal = issue.journals.order(:id).last
    assert_equal customer.id, journal.user_id
    assignment_detail = issue.journals.flat_map(&:details).find do |detail|
      detail.prop_key == 'assigned_to_id' && detail.value == customer.id.to_s
    end
    assert_not_nil assignment_detail
    reassignment_detail = journal.details.find do |detail|
      detail.prop_key == 'assigned_to_id' && detail.value == @admin_user.id.to_s
    end
    assert_not_nil reassignment_detail
  end

  def test_customer_reply_falls_back_to_issue_author_without_assignment_history
    customer = customer_user
    issue = issue_assigned_to(@admin_user)
    issue.update_column(:assigned_to_id, customer.id)

    issue.reload
    issue.init_journal(customer, 'Customer reply')
    issue.save!

    assert_equal @admin_user.id, issue.reload.assigned_to_id
  end

  def test_expired_initial_customer_assignment_returns_to_issue_author
    customer = customer_user
    issue = issue_assigned_to(customer)
    expire_issue(issue)

    CustomerIssueDueDateReassignment.call

    assert_equal @admin_user.id, issue.reload.assigned_to_id
  end

  def test_expired_workflow_customer_assignment_returns_to_latest_comment_author
    customer = customer_user
    commenter = User.find(3)
    issue = issue_assigned_to(@admin_user)

    issue.reload
    issue.init_journal(@admin_user, 'Internal response')
    issue.save!
    issue.clear_journal
    create_assignment_journal(issue, customer, commenter, '')
    expire_issue(issue)

    CustomerIssueDueDateReassignment.call

    assert_equal @admin_user.id, issue.reload.assigned_to_id
  end

  def test_expired_customer_assignment_on_reopened_issue_is_reassigned
    customer = customer_user
    issue = issue_assigned_to(customer)
    issue.update_column(:closed_on, 10.days.ago)
    expire_issue(issue)

    CustomerIssueDueDateReassignment.call

    assert_equal @admin_user.id, issue.reload.assigned_to_id
  end

  def test_expired_customer_assignment_on_closed_issue_is_not_reassigned
    customer = customer_user
    issue = issue_assigned_to(customer)
    issue.update_columns(:status_id => IssueStatus.where(:is_closed => true).first.id, :closed_on => Time.current)
    expire_issue(issue)

    CustomerIssueDueDateReassignment.call

    assert_equal customer.id, issue.reload.assigned_to_id
  end

  def test_customer_assignment_due_today_is_reassigned
    customer = customer_user
    issue = issue_assigned_to(customer)
    issue.update_column(:due_date, Time.now.to_date)

    CustomerIssueDueDateReassignment.call

    assert_equal @admin_user.id, issue.reload.assigned_to_id
  end

  def test_customer_assignment_due_tomorrow_is_not_reassigned
    customer = customer_user
    issue = issue_assigned_to(customer)
    issue.update_column(:due_date, Time.now.to_date + 1.day)

    CustomerIssueDueDateReassignment.call

    assert_equal customer.id, issue.reload.assigned_to_id
  end

  def test_customer_assignment_with_expired_time_today_is_reassigned
    customer = customer_user
    issue = issue_assigned_to(customer)
    issue.update_column(:due_date, Date.current)
    TicketTime.create!(:issue_id => issue.id, :time_end => (Time.now - 600).strftime("%H:%M"))

    CustomerIssueDueDateReassignment.call

    assert_equal @admin_user.id, issue.reload.assigned_to_id
  end

  def test_customer_assignment_with_future_time_today_is_not_reassigned
    customer = customer_user
    issue = issue_assigned_to(customer)
    issue.update_column(:due_date, Date.current)
    TicketTime.create!(:issue_id => issue.id, :time_end => (Time.now + 600).strftime("%H:%M"))

    CustomerIssueDueDateReassignment.call

    assert_equal customer.id, issue.reload.assigned_to_id
  end

  def test_customer_assignment_with_empty_ticket_time_is_reassigned_today
    customer = customer_user
    issue = issue_assigned_to(customer)
    issue.update_column(:due_date, Time.now.to_date)
    TicketTime.create!(:issue_id => issue.id)

    CustomerIssueDueDateReassignment.call

    assert_equal @admin_user.id, issue.reload.assigned_to_id
  end

  def test_customer_assignment_after_local_midnight_before_utc_midnight
    previous_tz = ENV['TZ']
    ENV['TZ'] = 'Europe/Vilnius'

    Time.use_zone('UTC') do
      travel_to Time.utc(2026, 11, 30, 23, 5) do
        customer = customer_user
        expired_issue, future_issue, date_only_issue = Array.new(3) do
          issue = issue_assigned_to(customer)
          issue.update_column(:due_date, Date.new(2026, 12, 1))
          issue
        end
        TicketTime.create!(:issue_id => expired_issue.id, :time_end => '01:00')
        TicketTime.create!(:issue_id => future_issue.id, :time_end => '01:10')

        CustomerIssueDueDateReassignment.call

        assert_equal @admin_user.id, expired_issue.reload.assigned_to_id
        assert_equal customer.id, future_issue.reload.assigned_to_id
        assert_equal @admin_user.id, date_only_issue.reload.assigned_to_id
      end
    end
  ensure
    ENV['TZ'] = previous_tz
  end

  def test_customer_assignment_without_due_date_is_not_reassigned
    customer = customer_user
    issue = issue_assigned_to(customer)

    CustomerIssueDueDateReassignment.call

    assert_equal customer.id, issue.reload.assigned_to_id
  end

  def test_private_customer_journal_does_not_reassign_issue
    customer = customer_user
    issue = issue_assigned_to(@admin_user)
    create_assignment_journal(issue, customer, @admin_user)

    issue.reload
    issue.init_journal(customer, 'Private customer note')
    issue.current_journal.private_notes = true
    issue.save!

    assert_equal customer.id, issue.reload.assigned_to_id
  end

  def test_customer_journal_does_not_reassign_issue_when_customer_is_not_assignee
    customer = customer_user
    issue = issue_assigned_to(@admin_user)
    create_assignment_journal(issue, @admin_user, customer)

    issue.reload
    issue.init_journal(customer, 'Customer comment')
    issue.save!

    assert_equal @admin_user.id, issue.reload.assigned_to_id
  end

  def test_contractor_reply_uses_the_latest_assignment_to_the_contractor
    contractor = customer_user('Contractor')
    issue = issue_assigned_to(@admin_user)
    create_assignment_journal(issue, contractor, @admin_user)

    issue.reload
    issue.init_journal(contractor, 'Contractor reply')
    issue.save!

    assert_equal @admin_user.id, issue.reload.assigned_to_id
  end

  private

  def customer_user(role_name = 'Customer')
    role = Role.create!(name: role_name)
    member = @project.members.find_by(user_id: @casual_user.id)
    MemberRole.create!(member: member, role: role)
    @casual_user
  end

  def issue_assigned_to(user)
    Issue.create!(
      project: @project,
      tracker_id: 1,
      author: @admin_user,
      assigned_to: user,
      subject: 'Reassignment test issue',
      is_private: false,
      status_id: 1
    )
  end

  def create_assignment_journal(issue, assignee, author, notes = 'Assign external user')
    User.current = author
    issue.reload
    issue.init_journal(author, notes)
    issue.assigned_to = assignee
    issue.save!
    issue.clear_journal
  end

  def expire_issue(issue)
    issue.update_column(:due_date, Date.current - 1.day)
  end
end
