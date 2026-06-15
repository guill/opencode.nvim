local state = require('opencode.state')
local permission_window = require('opencode.ui.permission_window')
local events = require('opencode.ui.renderer.events')
local event_scope = require('opencode.ui.event_scope')
local renderer = require('opencode.ui.renderer')
local session_lineage = require('opencode.ui.session_lineage')
local ctx = require('opencode.ui.renderer.ctx')
local Promise = require('opencode.promise')

describe('sub-agent permission replay via session lineage (parentID fallback)', function()
  ---@param parents table<string,string|false>  child session id -> parentID|false
  local function stub_sessions(parents)
    state.jobs.set_api_client({
      get_session = function(_self, id)
        return Promise.new():resolve({ id = id, parentID = parents[id] })
      end,
    })
  end

  local function emit_permission(id, session_id)
    event_scope.scoped_callback('permission.asked', events.on_permission_updated)({
      id = id,
      sessionID = session_id,
      permission = 'bash',
      patterns = { 'echo hi' },
      metadata = {},
    })
  end

  before_each(function()
    state.renderer.set_messages({})
    state.renderer.set_pending_permissions({})
    state.session.set_active({ id = 'session_parent' })

    permission_window.clear_all()
    permission_window._processing = false
    session_lineage.clear()

    ctx.render_state:reset()
    ctx.prev_line_count = 0
  end)

  after_each(function()
    -- Drain any in-flight lineage walk before tearing down shared state, so a
    -- late async callback cannot leak into the next test's assertions.
    vim.wait(500, function()
      return next(permission_window._lineage_pending) == nil
    end)
    permission_window.clear_all()
    session_lineage.clear()
    state.jobs.set_api_client(nil)
    state.session.set_active(nil)
  end)

  it('replays a direct-child permission whose task part metadata never appears', function()
    -- The parent task part stays "running" with no metadata.sessionId, so the
    -- sync scope can never link the child. Lineage resolves it via parentID.
    stub_sessions({ session_child = 'session_parent' })

    emit_permission('perm_child', 'session_child')
    assert.are.equal(0, permission_window.get_permission_count())
    assert.is_not_nil(permission_window._unscoped_buffer['perm_child'])

    renderer.on_emit_events_finished()
    vim.wait(1000, function()
      return permission_window.get_permission_count() > 0
    end)

    assert.are.equal(1, permission_window.get_permission_count())
    assert.is_nil(permission_window._unscoped_buffer['perm_child'])
  end)

  it('replays a deeply-nested descendant permission via the parent chain', function()
    stub_sessions({ session_leaf = 'session_mid', session_mid = 'session_parent' })

    emit_permission('perm_leaf', 'session_leaf')
    renderer.on_emit_events_finished()
    vim.wait(1000, function()
      return permission_window.get_permission_count() > 0
    end)

    assert.are.equal(1, permission_window.get_permission_count())
  end)

  it('drops a foreign-session permission from the buffer once lineage says not_descendant', function()
    stub_sessions({ session_other = false })

    emit_permission('perm_foreign', 'session_other')
    assert.is_not_nil(permission_window._unscoped_buffer['perm_foreign'])

    renderer.on_emit_events_finished()
    vim.wait(500, function()
      return next(permission_window._lineage_pending) == nil
    end)

    assert.are.equal(0, permission_window.get_permission_count())
    -- authoritative not_descendant: dropped so it stops re-triggering lineage
    assert.is_nil(permission_window._unscoped_buffer['perm_foreign'])
  end)

  it('keeps a permission buffered when lineage is unknown (transport failure)', function()
    state.jobs.set_api_client({
      get_session = function()
        return Promise.new():reject('network down')
      end,
    })

    emit_permission('perm_child', 'session_child')
    renderer.on_emit_events_finished()
    vim.wait(500, function()
      return next(permission_window._lineage_pending) == nil
    end)

    assert.are.equal(0, permission_window.get_permission_count())
    -- unknown is inconclusive: keep buffered for a later retry, do not drop
    assert.is_not_nil(permission_window._unscoped_buffer['perm_child'])
  end)

  it('does not replay into the wrong view if the active session changed mid-resolution', function()
    -- get_session resolves on a later tick; switch the active session before it
    -- lands so the async result targets a session the user no longer views.
    local deferred = Promise.new()
    state.jobs.set_api_client({
      get_session = function(_self, id)
        if id == 'session_child' then
          return deferred
        end
        return Promise.new():resolve({ id = id, parentID = false })
      end,
    })

    emit_permission('perm_child', 'session_child')
    renderer.on_emit_events_finished()

    -- User switches away before the parent lookup resolves.
    state.session.set_active({ id = 'session_unrelated' })
    deferred:resolve({ id = 'session_child', parentID = 'session_parent' })
    vim.wait(500, function()
      return not permission_window._lineage_pending['session_child']
    end)

    assert.are.equal(0, permission_window.get_permission_count())
  end)

  it('shares one in-flight lineage lookup for multiple permissions from the same child', function()
    local calls = 0
    state.jobs.set_api_client({
      get_session = function(_self, id)
        calls = calls + 1
        return Promise.new():resolve({ id = id, parentID = 'session_parent' })
      end,
    })

    emit_permission('perm_a', 'session_child')
    emit_permission('perm_b', 'session_child')
    renderer.on_emit_events_finished()
    vim.wait(1000, function()
      return permission_window.get_permission_count() >= 2
    end)

    assert.are.equal(2, permission_window.get_permission_count())
    assert.are.equal(1, calls)
  end)
end)
