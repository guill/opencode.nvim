local event_scope = require('opencode.ui.event_scope')
local state = require('opencode.state')
local ctx = require('opencode.ui.renderer.ctx')
local permission_window = require('opencode.ui.permission_window')

describe('event_scope', function()
  before_each(function()
    state.session.set_active({ id = 'session_active' })
    state.renderer.set_messages({})
    ctx.render_state:reset()
    permission_window.clear_all()
  end)

  after_each(function()
    state.session.set_active(nil)
    state.renderer.set_messages({})
    ctx.render_state:reset()
    permission_window.clear_all()
  end)

  it('has a scope policy for every renderer event subscription', function()
    for _, sub in ipairs(require('opencode.ui.renderer').event_subscriptions()) do
      assert.is_true(event_scope.has_policy(sub[1]), 'Missing event scope policy for ' .. sub[1])
    end
  end)

  it('rejects events without an explicit policy', function()
    assert.is_false(event_scope.should_handle('unknown.event', {}))
  end)

  it('accepts active session events', function()
    assert.is_true(event_scope.should_handle('session.compacted', {
      sessionID = 'session_active',
    }))
  end)

  it('rejects unrelated session events', function()
    assert.is_false(event_scope.should_handle('session.compacted', {
      sessionID = 'session_other',
    }))
  end)

  it('rejects malformed session-scoped events', function()
    assert.is_false(event_scope.should_handle('session.compacted', {}))
  end)

  it('rejects message parts from unrelated sessions', function()
    assert.is_false(event_scope.should_handle('message.part.updated', {
      part = {
        id = 'part_other',
        messageID = 'message_other',
        sessionID = 'session_other',
        type = 'text',
      },
    }))
  end)

  it('accepts child-session tool parts before the parent task part is indexed', function()
    assert.is_true(event_scope.should_handle('message.part.updated', {
      part = {
        id = 'part_child_tool',
        messageID = 'message_child',
        sessionID = 'session_child',
        type = 'tool',
      },
    }))
  end)

  it('keeps legacy interactive ask events visible', function()
    assert.is_true(event_scope.should_handle('permission.asked', {
      id = 'permission_legacy',
    }))
  end)

  it('rejects but buffers a child-session permission.asked before the parent task part is indexed', function()
    -- Guard: the child<->task-part link must be absent, reproducing the race.
    assert.is_nil(ctx.render_state:get_task_part_by_child_session('session_child'))

    assert.is_false(event_scope.should_handle('permission.asked', {
      id = 'permission_child',
      sessionID = 'session_child',
    }))
    assert.is_not_nil(permission_window._unscoped_buffer['permission_child'])
  end)

  it('buffers a child-session permission.updated before the parent task part is indexed', function()
    assert.is_false(event_scope.should_handle('permission.updated', {
      id = 'permission_child',
      sessionID = 'session_child',
    }))
    assert.is_not_nil(permission_window._unscoped_buffer['permission_child'])
  end)

  it('accepts a child-session permission once its parent task part is indexed', function()
    ctx.render_state:set_part({
      id = 'task_part',
      messageID = 'message_task',
      tool = 'task',
      state = {
        metadata = {
          sessionId = 'session_child',
        },
      },
    }, 1, 1)

    assert.is_true(event_scope.should_handle('permission.asked', {
      id = 'permission_child',
      sessionID = 'session_child',
    }))
    assert.is_nil(permission_window._unscoped_buffer['permission_child'])
  end)

  it('removes a queued child-session permission when its reply arrives without a sync task-part link', function()
    -- Regression: with the parent task-part link absent (the real subagent
    -- condition), permission.asked still queues the prompt via its async-lineage
    -- fallback, but permission.replied previously did cleanup-only and never ran
    -- on_permission_replied -> remove_permission, so the prompt lingered and the
    -- queue grew on every auto-approved subagent reply.
    assert.is_nil(ctx.render_state:get_task_part_by_child_session('session_child'))

    permission_window.add_permission({
      id = 'permission_child',
      sessionID = 'session_child',
    })
    assert.equals(1, permission_window.get_permission_count())

    event_scope.should_handle('permission.replied', {
      sessionID = 'session_child',
      permissionID = 'permission_child',
      response = 'once',
    })

    assert.equals(0, permission_window.get_permission_count())
  end)

  it('rejects a permission.replied from a wholly unrelated session', function()
    -- Guard against over-broadening: a non-descendant session's reply stays filtered.
    assert.is_false(event_scope.should_handle('permission.replied', {
      sessionID = 'session_unrelated',
      permissionID = 'permission_unrelated',
      response = 'once',
    }))
  end)

  it('does not buffer permission events with no session id and no active session', function()
    state.session.set_active(nil)
    assert.is_false(event_scope.should_handle('permission.asked', {
      id = 'permission_orphan',
      sessionID = 'session_child',
    }))
    -- buffer_unscoped runs, but there is no active session to ever replay into;
    -- retry_buffered re-checks scope each batch and never forwards it.
    permission_window.retry_buffered()
    assert.is_nil(permission_window._permission_queue[1])
  end)

  it('returns a stable wrapper for the same event and callback', function()
    local callback = function() end

    assert.are.equal(
      event_scope.scoped_callback('session.updated', callback),
      event_scope.scoped_callback('session.updated', callback)
    )
  end)
end)
