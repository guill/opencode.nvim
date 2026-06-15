---@type OpencodeState
local state = require('opencode.state')
local log = require('opencode.log')

local M = {
  actions = {},
}

local permission_subcommands = { 'accept', 'accept_all', 'deny' }

---@param message string
local function invalid_arguments(message)
  error({
    code = 'invalid_arguments',
    message = message,
  }, 0)
end

---@param answer? 'once'|'always'|'reject'
---@param permission? OpencodePermission
function M.actions.respond_to_permission(answer, permission)
  answer = answer or 'once'

  local permission_window = require('opencode.ui.permission_window')
  local current_permission = permission or permission_window.get_current_permission()
  if not current_permission then
    vim.notify('No permission request to accept', vim.log.levels.WARN)
    return
  end

  if permission_window.is_resolved(current_permission.id) then
    log.debug('permission.respond_to_permission: id=%s already resolved, skipping reply', current_permission.id)
    return
  end
  permission_window.mark_resolved(current_permission.id)

  -- DIAGNOSTIC: correlate "reply sent" with the server's permission.replied
  -- event and the HTTP outcome. A reply whose deferred is never resolved (no
  -- replied event, no error surfaced) hangs the sub-agent.
  log.debug(
    'permission.respond_to_permission: SENDING reply id=%s sessionID=%s response=%s',
    current_permission.id,
    current_permission.sessionID or 'nil',
    answer
  )

  state.api_client
    :respond_to_permission(current_permission.sessionID, current_permission.id, { response = answer })
    :and_then(function(result)
      log.debug(
        'permission.respond_to_permission: reply POST RESOLVED id=%s result=%s',
        current_permission.id,
        vim.inspect(result)
      )
    end)
    :catch(function(err)
      -- A same-session cascade (always/reject) can resolve sibling permissions
      -- server-side, so a later reply finds the id already gone. That is an
      -- expected race, not a user-facing error: drop it from the queue quietly.
      if type(err) == 'table' and err._tag == 'PermissionNotFoundError' then
        log.debug(
          'permission.respond_to_permission: reply POST got PermissionNotFoundError id=%s (treated benign)',
          current_permission.id
        )
        vim.schedule(function()
          permission_window.remove_permission(current_permission.id)
        end)
        return
      end
      -- Transient failure: the reply never landed but on_select already
      -- dequeued the permission, so re-queue it (clearing the resolved mark
      -- first) — otherwise its server-side request stays pending forever.
      log.debug(
        'permission.respond_to_permission: reply POST REJECTED id=%s err=%s (re-queueing)',
        current_permission.id,
        vim.inspect(err)
      )
      vim.schedule(function()
        permission_window.unmark_resolved(current_permission.id)
        permission_window.add_permission(current_permission)
        vim.notify('Failed to reply to permission: ' .. vim.inspect(err), vim.log.levels.ERROR)
      end)
    end)
end

---@param permission? OpencodePermission
function M.actions.permission_accept(permission)
  M.actions.respond_to_permission('once', permission)
end

---@param permission? OpencodePermission
function M.actions.permission_accept_all(permission)
  M.actions.respond_to_permission('always', permission)
end

---@param permission? OpencodePermission
function M.actions.permission_deny(permission)
  M.actions.respond_to_permission('reject', permission)
end

function M.actions.question_answer()
  local question_window = require('opencode.ui.question_window')
  local question_info = question_window.get_current_question_info()
  if question_info and question_info.options and question_info.options[1] then
    question_window._answer_with_option(1)
  end
end

function M.actions.question_other()
  local question_window = require('opencode.ui.question_window')
  if question_window.has_question() then
    question_window._answer_with_custom()
  end
end

---@type table<string, fun(permission?: OpencodePermission): nil>
local permission_subcommand_actions = {
  accept = M.actions.permission_accept,
  accept_all = M.actions.permission_accept_all,
  deny = M.actions.permission_deny,
}

M.command_defs = {
  permission = {
    desc = 'Respond to permissions (accept/accept_all/deny)',
    completions = permission_subcommands,
    nested_subcommand = { allow_empty = false },
    execute = function(args)
      local subcmd = args[1]
      local index = tonumber(args[2])
      local permission = nil

      if index then
        local permission_window = require('opencode.ui.permission_window')
        local permissions = permission_window.get_all_permissions()
        if not permissions or not permissions[index] then
          error({
            code = 'invalid_arguments',
            message = 'Invalid permission index: ' .. tostring(index),
          }, 0)
        end

        permission = permissions[index]
      end

      local action = permission_subcommand_actions[subcmd]
      if not action then
        invalid_arguments('Invalid permission subcommand. Use: accept, accept_all, or deny')
      end

      action(permission)
    end,
  },
}

return M
