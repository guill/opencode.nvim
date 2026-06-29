local state = require('opencode.state')
local session_scope = require('opencode.ui.session_scope')
local log = require('opencode.log')

local M = {}

local function active_session_id()
  return state.active_session and state.active_session.id
end

---@param session_id string|nil
---@return boolean
local function active_session(session_id)
  if not session_id or session_id == '' then
    return false
  end

  return session_scope.belongs_to_active_session({ sessionID = session_id })
end

---@param properties table|nil
---@return boolean
local function active_session_update(properties)
  local session = properties and properties.info
  return session and session.id and session.id == active_session_id()
end

---@param properties table|nil
---@return boolean
local function active_message(properties)
  local message = properties and properties.info
  return active_session(message and message.sessionID)
end

---@param properties table|nil
---@return boolean
local function active_part(properties)
  local part = properties and properties.part
  if active_session(part and part.sessionID) then
    return true
  end

  -- Task child events may arrive before their parent task part is indexed.
  return part
    and state.active_session
    and part.sessionID
    and part.sessionID ~= ''
    and (part.tool ~= nil or part.type == 'tool')
end

---@param properties table|nil
---@return boolean
local function active_question_reply(properties)
  if not properties or not properties.requestID then
    return false
  end

  return require('opencode.ui.question_window').matches_active_question({
    id = properties.requestID,
  })
end

---@type table<string, fun(properties: table|nil): boolean>
local policies = {
  ['session.updated'] = active_session_update,
  ['session.compacted'] = function(properties)
    return active_session(properties and properties.sessionID)
  end,
  ['session.error'] = function(properties)
    return active_session(properties and properties.sessionID)
  end,
  ['message.updated'] = active_message,
  ['message.removed'] = function(properties)
    return active_session(properties and properties.sessionID)
  end,
  ['message.part.updated'] = active_part,
  ['message.part.removed'] = function(properties)
    return active_session(properties and properties.sessionID)
  end,
  ['permission.updated'] = session_scope.belongs_to_active_session,
  ['permission.asked'] = session_scope.belongs_to_active_session,
  ['permission.replied'] = function(properties)
    return active_session(properties and properties.sessionID)
  end,
  ['question.asked'] = session_scope.belongs_to_active_session,
  ['question.replied'] = active_question_reply,
  ['question.rejected'] = active_question_reply,
  ['file.edited'] = function()
    return true
  end,
  ['custom.restore_point.created'] = function()
    return true
  end,
  ['custom.emit_events.finished'] = function()
    return true
  end,
}

---@param event_name string
---@return boolean
function M.has_policy(event_name)
  return policies[event_name] ~= nil
end

---Whether an event name is a permission event we want inbound trace logging for.
---@param event_name string
---@return boolean
local function is_permission_event(event_name)
  return event_name == 'permission.asked'
    or event_name == 'permission.updated'
    or event_name == 'permission.replied'
end

---Whether an event name carries an askable permission payload (id + sessionID).
---@param event_name string
---@return boolean
local function is_askable_permission_event(event_name)
  return event_name == 'permission.asked' or event_name == 'permission.updated'
end

---@param event_name string
---@param properties table|nil
---@return boolean
function M.should_handle(event_name, properties)
  local policy = policies[event_name]
  if not policy then
    if is_permission_event(event_name) then
      log.debug(
        'event_scope: %s has no policy, dropped (id=%s sessionID=%s)',
        event_name,
        properties and properties.id or 'nil',
        properties and properties.sessionID or 'nil'
      )
    end
    return false
  end

  local handled = policy(properties)

  -- Inbound trace for permission events: a sub-agent permission that is
  -- filtered out here never reaches the UI and hangs the tool fiber, so make
  -- the drop (and the deciding session ids) observable in the debug log.
  if is_permission_event(event_name) then
    log.debug(
      'event_scope: %s handled=%s (id=%s sessionID=%s active=%s)',
      event_name,
      tostring(handled),
      properties and properties.id or 'nil',
      properties and properties.sessionID or 'nil',
      (state.active_session and state.active_session.id) or 'nil'
    )
  end

  if not handled then
    if is_askable_permission_event(event_name) then
      -- Race: a sub-agent's permission.asked can arrive before its parent task
      -- part (carrying state.metadata.sessionId) is indexed, so scope rejects a
      -- permission that really belongs to a child of the active session. Buffer
      -- such rejects and replay them once the link appears -- see
      -- permission_window.retry_buffered, driven by custom.emit_events.finished.
      require('opencode.ui.permission_window').buffer_unscoped(properties)
    elseif event_name == 'permission.replied' then
      -- A child permission.replied can itself be scope-filtered (its session is
      -- not active). Without local cleanup the matching buffered entry would
      -- survive and later replay a permission the server already resolved.
      local reply_id = properties and (properties.permissionID or properties.requestID)
      if properties and reply_id then
        local permission_window = require('opencode.ui.permission_window')

        -- If the prompt is already queued (shown via the permission.asked
        -- async-lineage fallback when the sync task-part link was absent), the
        -- scope check on its reply fails for the same reason -- but the queued id
        -- is authoritative and the prompt is on screen, so run the full removal
        -- instead of cleanup-only. Otherwise on_permission_replied never runs and
        -- the prompt lingers, with the queue growing on every subagent reply.
        local is_queued = false
        for _, queued in ipairs(permission_window.get_all_permissions()) do
          if queued.id == reply_id then
            is_queued = true
            break
          end
        end

        if is_queued then
          require('opencode.ui.renderer.events').on_permission_replied(properties)
        else
          log.debug(
            'event_scope: permission.replied FILTERED for id=%s sessionID=%s active=%s '
              .. '(not queued; local cleanup only)',
            reply_id,
            properties.sessionID or 'nil',
            (state.active_session and state.active_session.id) or 'nil'
          )
          permission_window.mark_resolved(reply_id)
          permission_window.drop_buffered(reply_id)
        end
      end
    end
  end

  return handled
end

local wrappers = {}

---@param event_name string
---@param callback function
---@return function
function M.scoped_callback(event_name, callback)
  wrappers[event_name] = wrappers[event_name] or setmetatable({}, { __mode = 'k' })
  if not wrappers[event_name][callback] then
    wrappers[event_name][callback] = function(properties)
      if M.should_handle(event_name, properties) then
        callback(properties)
      end
    end
  end

  return wrappers[event_name][callback]
end

return M
