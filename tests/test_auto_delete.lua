-- Offline harness for the "Delete files automatically" setting: with it
-- on, run_planned must apply the Delete choice to every detected deletion
-- WITHOUT ever showing the batch dialog, and must still surface conflicts
-- and reach the summary/on_done. With it off (default), the dialog flow
-- stays exactly as before (parked job, dialog on screen). Also pins that
-- the open-document filter runs BEFORE auto-delete: the book you are
-- reading is never auto-deleted, silently and without a dialog.
-- Runs the REAL runner on the REAL bg engine against stubbed widgets.
-- Run from repo root:  lua5.1 tests/test_auto_delete.lua
package.path = (arg[0]:match("^(.*)/[^/]+$") or ".") .. "/../?.lua;" .. package.path

local shown, closed = {}, {}
package.loaded["ui/uimanager"] = {
    show = function(_, w) table.insert(shown, w) end,
    close = function(_, w) table.insert(closed, w) end,
    forceRePaint = function() end,
    broadcastEvent = function() end,
    scheduleIn = function() end,
    nextTick = function(_, f) f() end,
}
package.loaded["ui/widget/infomessage"] = { new = function(_, t)
    return { class = "InfoMessage", text = t.text, timeout = t.timeout }
end }
local dialogs = {}
package.loaded["ui/widget/buttondialogtitle"] = { new = function(_, t)
    local o = { class = "ButtonDialogTitle", title = t.title, buttons = t.buttons,
                tap_close_callback = t.tap_close_callback,
                getAddedWidgetAvailableWidth = function() return 600 end,
                addWidget = function(self, w) self.added = self.added or {}
                    table.insert(self.added, w) end }
    table.insert(dialogs, o)
    return o
end }
package.loaded["ui/event"] = { new = function(_, name) return { name = name } end }
package.loaded["logger"] = { dbg = function() end, info = function() end,
                             warn = function() end, error = function() end }
package.loaded["gettext"] = setmetatable({}, { __call = function(_, s) return s end })
package.loaded["ffi/util"] = { template = function(s) return s end, realpath = function(p) return p end }
package.loaded["triggers"] = {
    acquire_sync_lock = function() end, release_sync_lock = function() end,
    check_in_flight = function() return false end,
}

-- The setting under test, plus capture of the exact key the runner reads.
local deletions_auto = false
local keys_read = {}
package.loaded["settings"] = {
    get = function(key, default)
        table.insert(keys_read, key)
        if key == "deletions_auto" then return deletions_auto end
        return default
    end,
}

local applied = {}
package.loaded["sync"] = {
    do_action = function(plan_obj, kind, action)
        table.insert(applied, { kind = kind, rel = action.rel })
        return true
    end,
    save_cache = function() end,
}

-- Lazily required inside deletion_dialog_body (batch dialog list pane).
package.loaded["ui/font"] = { getFace = function() return { size = 18 } end }
package.loaded["ui/geometry"] = { new = function(_, t) return t end }
package.loaded["ui/size"] = { padding = { default = 5 }, margin = {}, border = {} }
package.loaded["device"] = {
    screen = { getHeight = function() return 1404 end, getWidth = function() return 1072 end },
}
package.loaded["ui/widget/textboxwidget"] = {
    new = function(_, t)
        return { class = "TextBoxWidget", text = t.text,
                 getTextHeight = function() return 400 end }
    end,
}
package.loaded["ui/widget/container/scrollablecontainer"] = {
    new = function(_, t) return { class = "ScrollableContainer", dimen = t.dimen, content = t[1] } end,
}

local runner = require("runner")
local bg = require("bg")

local failures = 0
local function check(name, cond, extra)
    if cond then print("PASS  " .. name)
    else
        failures = failures + 1
        print("FAIL  " .. name .. (extra and ("  [" .. extra .. "]") or ""))
    end
end

local LIB = "/mnt/onboard/Vahid"
local function fake_plan(deletions, conflicts)
    return {
        local_folder = LIB,
        server_url = "https://x.example/dav", username = "u", password = "p",
        cache_files = {},
        actions = {
            to_download = {}, to_upload = {},
            conflicts = conflicts or {},
            deletions = deletions or {},
            skipped_unchanged = 0, baselined = 0,
        },
    }
end
local function del(kind, rel)
    return {
        kind = kind, rel = rel,
        remote_url = "https://x.example/dav/" .. rel,
        local_path = LIB .. "/" .. rel,
    }
end

local function scenario(auto)
    shown, closed, dialogs, applied, keys_read = {}, {}, {}, {}, {}
    deletions_auto = auto
end

-- 1: auto ON — no dialog ever, every deletion applied as "delete",
--    right kinds per direction, counters, settings key namespaced right.
scenario(true)
local done_calls = 0
bg.spawn("auto-on", function()
    runner.run_planned(function()
        return fake_plan({ del("local_gone", "gone1.pdf"), del("local_gone", "gone2.pdf"),
                           del("remote_gone", "lost1.pdf") })
    end, {}, { on_done = function() done_calls = done_calls + 1 end, toast = true })
end)
check("auto: no dialog shown", #dialogs == 0 and #shown == 2
    and shown[2].class == "InfoMessage" and (shown[2].timeout or 0) > 0,
    "dialogs=" .. #dialogs)
check("auto: all three propagated", #applied == 3, tostring(#applied))
check("auto: right kinds",
    applied[1].kind == "delete_remote" and applied[2].kind == "delete_remote"
    and applied[3].kind == "delete_local", applied[3] and applied[3].kind)
check("auto: on_done once, job retired",
    done_calls == 1 and bg.job_name() == nil)
check("auto: setting read through the prefixed getter key",
    (function()
        for _, k in ipairs(keys_read) do if k == "deletions_auto" then return true end end
        return false
    end)(), table.concat(keys_read, ","))

-- 2: auto ON with the open book among the deletions — the filter runs
--    BEFORE the auto branch: the open book must survive untouched, no
--    dialog, no action for it.
scenario(true)
done_calls = 0
bg.spawn("auto-open-doc", function()
    runner.run_planned(function()
        return fake_plan({ del("local_gone", "book/open.pdf"),
                           del("local_gone", "book/other.pdf") })
    end, {}, { on_done = function() done_calls = done_calls + 1 end, toast = true,
               open_document_path = LIB .. "/book/open.pdf" })
end)
check("auto + open doc: only the non-open deletion applied",
    #applied == 1 and applied[1].rel == "book/other.pdf", tostring(#applied))
check("auto + open doc: no dialog, flow completed",
    #dialogs == 0 and done_calls == 1)

-- 3: auto OFF (default) — the batch dialog flow is untouched: the job
--    parks, a dialog is on screen, answering it drives the rest.
scenario(false)
done_calls = 0
bg.spawn("auto-off", function()
    runner.run_planned(function()
        return fake_plan({ del("local_gone", "gone1.pdf") })
    end, {}, { on_done = function() done_calls = done_calls + 1 end, toast = true })
end)
check("manual: dialog shown and job parked",
    #dialogs == 1 and done_calls == 0 and bg.job_name() == "auto-off")
dialogs[1].tap_close_callback() -- dismissal = Later
check("manual: dismissal defers, flow resumes",
    done_calls == 1 and #applied == 0 and bg.job_name() == nil)

-- 4: auto ON does NOT silence conflicts — they still surface per file.
scenario(true)
done_calls = 0
bg.spawn("auto-conflict", function()
    runner.run_planned(function()
        return fake_plan({ del("local_gone", "gone1.pdf") },
            { { rel = "both.pdf", local_path = LIB .. "/both.pdf" } })
    end, {}, { on_done = function() done_calls = done_calls + 1 end, toast = true })
end)
-- The flow runs synchronously until it parks on the conflict dialog, so
-- at this point the ONLY dialog on screen is the conflict one: no
-- deletion batch dialog was ever built (the check would see #dialogs==2).
check("auto: deletions applied silently", #applied == 1 and #dialogs == 1
    and dialogs[1].title:find("Conflict") ~= nil,
    "applied=" .. #applied .. " dialogs=" .. #dialogs)
check("auto: conflict still surfaces",
    done_calls == 0 and bg.job_name() == "auto-conflict",
    "dialogs=" .. #dialogs)
for _, row in ipairs(dialogs[1].buttons) do
    for _, b in ipairs(row) do
        if b.text == "Skip" then b.callback() end
    end
end
check("auto: answering the conflict finishes the flow",
    done_calls == 1 and bg.job_name() == nil)

os.exit(failures == 0 and 0 or 1)
