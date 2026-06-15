local session_lineage = require('opencode.ui.session_lineage')
local state = require('opencode.state')
local Promise = require('opencode.promise')

describe('session_lineage', function()
  before_each(function()
    session_lineage.clear()
    state.jobs.set_api_client(nil)
  end)

  after_each(function()
    session_lineage.clear()
    state.jobs.set_api_client(nil)
  end)

  describe('is_descendant_cached', function()
    it('returns true for the same session', function()
      assert.is_true(session_lineage.is_descendant_cached('ses_a', 'ses_a'))
    end)

    it('returns nil when a parent link is unknown', function()
      assert.is_nil(session_lineage.is_descendant_cached('ses_root', 'ses_child'))
    end)

    it('returns true for a direct child once the link is cached', function()
      session_lineage.note_session({ id = 'ses_child', parentID = 'ses_root' })
      assert.is_true(session_lineage.is_descendant_cached('ses_root', 'ses_child'))
    end)

    it('returns false when the chain reaches a root without the ancestor', function()
      session_lineage.note_session({ id = 'ses_child', parentID = false })
      assert.is_false(session_lineage.is_descendant_cached('ses_root', 'ses_child'))
    end)

    it('walks multiple cached hops', function()
      session_lineage.note_session({ id = 'ses_leaf', parentID = 'ses_mid' })
      session_lineage.note_session({ id = 'ses_mid', parentID = 'ses_root' })
      assert.is_true(session_lineage.is_descendant_cached('ses_root', 'ses_leaf'))
    end)
  end)

  describe('resolve_descendant', function()
    it('resolves descendant for a direct child via get_session', function()
      state.jobs.set_api_client({
        get_session = function(_self, id)
          assert.are.equal('ses_child', id)
          return Promise.new():resolve({ id = 'ses_child', parentID = 'ses_root' })
        end,
      })

      local result = nil
      session_lineage.resolve_descendant('ses_root', 'ses_child', function(status)
        result = status
      end)

      vim.wait(500, function()
        return result ~= nil
      end)
      assert.are.equal(session_lineage.DESCENDANT, result)
    end)

    it('resolves descendant for a deeply nested descendant', function()
      local chain = {
        ses_leaf = 'ses_mid',
        ses_mid = 'ses_root',
      }
      state.jobs.set_api_client({
        get_session = function(_self, id)
          return Promise.new():resolve({ id = id, parentID = chain[id] or false })
        end,
      })

      local result = nil
      session_lineage.resolve_descendant('ses_root', 'ses_leaf', function(status)
        result = status
      end)

      vim.wait(500, function()
        return result ~= nil
      end)
      assert.are.equal(session_lineage.DESCENDANT, result)
    end)

    it('resolves not_descendant for an unrelated session', function()
      state.jobs.set_api_client({
        get_session = function(_self, id)
          return Promise.new():resolve({ id = id, parentID = false })
        end,
      })

      local result = nil
      session_lineage.resolve_descendant('ses_root', 'ses_other', function(status)
        result = status
      end)

      vim.wait(500, function()
        return result ~= nil
      end)
      assert.are.equal(session_lineage.NOT_DESCENDANT, result)
    end)

    it('resolves unknown (not error) when get_session rejects', function()
      state.jobs.set_api_client({
        get_session = function()
          return Promise.new():reject('boom')
        end,
      })

      local result = nil
      session_lineage.resolve_descendant('ses_root', 'ses_child', function(status)
        result = status
      end)

      vim.wait(500, function()
        return result ~= nil
      end)
      assert.are.equal(session_lineage.UNKNOWN, result)
    end)

    it('resolves unknown with no api_client', function()
      local result = nil
      session_lineage.resolve_descendant('ses_root', 'ses_child', function(status)
        result = status
      end)
      assert.are.equal(session_lineage.UNKNOWN, result)
    end)

    it('resolves unknown (not not_descendant) for an empty/malformed session response', function()
      state.jobs.set_api_client({
        get_session = function()
          return Promise.new():resolve(nil)
        end,
      })

      local result = nil
      session_lineage.resolve_descendant('ses_root', 'ses_child', function(status)
        result = status
      end)

      vim.wait(500, function()
        return result ~= nil
      end)
      -- a successful-but-empty response is inconclusive, so it must not be
      -- cached as a root nor reported as authoritatively unrelated
      assert.are.equal(session_lineage.UNKNOWN, result)
      assert.is_nil(session_lineage.is_descendant_cached('ses_root', 'ses_child'))
    end)

    it('caches resolved parent links for subsequent sync checks', function()
      local calls = 0
      state.jobs.set_api_client({
        get_session = function(_self, id)
          calls = calls + 1
          return Promise.new():resolve({ id = id, parentID = 'ses_root' })
        end,
      })

      session_lineage.resolve_descendant('ses_root', 'ses_child', function() end)
      vim.wait(500, function()
        return session_lineage.is_descendant_cached('ses_root', 'ses_child') ~= nil
      end)

      assert.is_true(session_lineage.is_descendant_cached('ses_root', 'ses_child'))
      assert.are.equal(1, calls)
    end)

    it('terminates on a cyclic parent chain reporting unknown (not authoritative)', function()
      local cycle = { ses_a = 'ses_b', ses_b = 'ses_a' }
      state.jobs.set_api_client({
        get_session = function(_self, id)
          return Promise.new():resolve({ id = id, parentID = cycle[id] })
        end,
      })

      local result = nil
      session_lineage.resolve_descendant('ses_root', 'ses_a', function(status)
        result = status
      end)

      vim.wait(500, function()
        return result ~= nil
      end)
      assert.are.equal(session_lineage.UNKNOWN, result)
    end)
  end)

  describe('clear', function()
    it('drops cached parent links', function()
      session_lineage.note_session({ id = 'ses_child', parentID = 'ses_root' })
      assert.is_true(session_lineage.is_descendant_cached('ses_root', 'ses_child'))
      session_lineage.clear()
      assert.is_nil(session_lineage.is_descendant_cached('ses_root', 'ses_child'))
    end)
  end)
end)
