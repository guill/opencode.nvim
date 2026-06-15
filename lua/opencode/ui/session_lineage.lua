local state = require('opencode.state')
local log = require('opencode.log')

local M = {}

-- Tri-state ancestry result. `unknown` (transport failure / no api_client /
-- cycle / depth guard) is deliberately distinct from `not_descendant` (an
-- authoritative "reached a root without the ancestor"): callers must keep
-- retrying on `unknown` but may safely drop on `not_descendant`.
M.DESCENDANT = 'descendant'
M.NOT_DESCENDANT = 'not_descendant'
M.UNKNOWN = 'unknown'

-- session_id -> parentID (string) | false (no parent / root). nil means unknown.
M._parent_cache = {}
-- session_id -> true while a get_session walk for that id is in flight (dedup).
M._inflight = {}

-- Guards a pathological/cyclic parent chain from server data.
local MAX_WALK_DEPTH = 32

---Seed the parent cache from a Session object we already have (no fetch needed).
---@param session table|nil  -- expects { id, parentID }
function M.note_session(session)
  if not session or type(session.id) ~= 'string' or session.id == '' then
    return
  end
  M._parent_cache[session.id] = session.parentID or false
end

---Clear all cached lineage. Called on session reset / server reconnect.
function M.clear()
  M._parent_cache = {}
  M._inflight = {}
end

---Resolve a parent id from cache only (no fetch).
---@param session_id string
---@return string|false|nil  -- parentID, false (root), or nil (unknown)
local function cached_parent(session_id)
  return M._parent_cache[session_id]
end

---Synchronous ancestry check using only cached parent links.
---@param ancestor_id string|nil
---@param session_id string|nil
---@return boolean|nil  -- true/false if decidable from cache; nil if a link is unknown
function M.is_descendant_cached(ancestor_id, session_id)
  if not ancestor_id or ancestor_id == '' or not session_id or session_id == '' then
    return false
  end
  if ancestor_id == session_id then
    return true
  end

  local seen = {}
  local current = session_id
  for _ = 1, MAX_WALK_DEPTH do
    if seen[current] then
      return false -- cycle in cached data
    end
    seen[current] = true

    local parent = cached_parent(current)
    if parent == nil then
      return nil -- unknown link: caller must resolve async
    end
    if parent == false then
      return false -- reached a root without hitting ancestor_id
    end
    if parent == ancestor_id then
      return true
    end
    current = parent
  end
  return false -- depth guard
end

---Walk the parent chain from session_id toward the root, fetching each session
---from the server as needed, caching every link.
---
---Async because parent ids come only from the server (get_session); the buffered
---replay model in permission_window is the delivery mechanism for the result.
---@param ancestor_id string
---@param session_id string
---@param callback fun(status: 'descendant'|'not_descendant'|'unknown'): nil
function M.resolve_descendant(ancestor_id, session_id, callback)
  if not ancestor_id or ancestor_id == '' or not session_id or session_id == '' then
    callback(M.NOT_DESCENDANT)
    return
  end

  -- Fast path: fully decidable from cache.
  local cached = M.is_descendant_cached(ancestor_id, session_id)
  if cached ~= nil then
    callback(cached and M.DESCENDANT or M.NOT_DESCENDANT)
    return
  end

  if not state.api_client then
    log.debug('session_lineage.resolve_descendant: no api_client, cannot resolve %s', session_id)
    callback(M.UNKNOWN)
    return
  end

  -- Dedup: only one in-flight walk per leaf session.
  if M._inflight[session_id] then
    log.debug('session_lineage.resolve_descendant: walk already in flight for %s', session_id)
    return
  end
  M._inflight[session_id] = true

  local seen = {}
  local done = false

  ---@param status 'descendant'|'not_descendant'|'unknown'
  local function finish(status)
    if done then
      return
    end
    done = true
    M._inflight[session_id] = nil
    callback(status)
  end

  ---@param current string
  ---@param depth integer
  local function step(current, depth)
    -- A cycle or runaway depth means the chain is undecidable from this data,
    -- not that the session is unrelated -- report unknown so the caller retries.
    if depth > MAX_WALK_DEPTH then
      log.debug('session_lineage: max depth reached walking from %s', session_id)
      finish(M.UNKNOWN)
      return
    end
    if seen[current] then
      log.debug('session_lineage: cycle detected walking from %s', session_id)
      finish(M.UNKNOWN)
      return
    end
    seen[current] = true

    local parent = cached_parent(current)
    if parent == ancestor_id then
      finish(M.DESCENDANT)
      return
    end
    if parent == false then
      finish(M.NOT_DESCENDANT)
      return
    end
    if parent ~= nil then
      step(parent, depth + 1)
      return
    end

    -- Unknown link: fetch this session to learn its parentID.
    state.api_client
      :get_session(current)
      :and_then(function(session)
        -- A successful-but-empty/malformed response is inconclusive, not an
        -- authoritative "this is a root": don't cache or drop, report unknown.
        if type(session) ~= 'table' or type(session.id) ~= 'string' then
          finish(M.UNKNOWN)
          return
        end
        local parent_id = session.parentID or false
        M._parent_cache[current] = parent_id
        if parent_id == ancestor_id then
          finish(M.DESCENDANT)
        elseif type(parent_id) ~= 'string' then
          finish(M.NOT_DESCENDANT)
        else
          step(parent_id, depth + 1)
        end
      end)
      :catch(function(err)
        -- Transport failure is inconclusive, not authoritative: report unknown.
        log.debug('session_lineage: get_session(%s) failed: %s', current, vim.inspect(err))
        finish(M.UNKNOWN)
      end)
  end

  step(session_id, 1)
end

return M
