--[[--
AutoMargin: keeps the text block optically centered on the page, or aligned to
its top or bottom.

The page area is trimmed to a whole number of body lines and placed so the gap
above the first line's x-height (or ascenders) equals the gap below the last
line's baseline (or descenders), see automargin/layout. Aligned to the top or
bottom, the gap on that side equals the gap at the sides instead. Only the
margins given to crengine change: the user's settings are untouched, so turning
the plugin off brings back what they had.
]]

local Blitbuffer = require("ffi/blitbuffer")
local ConfirmBox = require("ui/widget/confirmbox")
local Dispatcher = require("dispatcher")
local InfoMessage = require("ui/widget/infomessage")
local MultiConfirmBox = require("ui/widget/multiconfirmbox")
local Layout = require("automargin/layout")
local Measure = require("automargin/measure")
local Notification = require("ui/widget/notification")
local Screen = require("device").screen
local SpinWidget = require("ui/widget/spinwidget")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local _ = require("gettext")
local T = require("ffi/util").template

-- Per book, as KOReader does: the book's own value once it has been opened,
-- and in G_reader_settings, the default (★) for newly opened books.
local ENABLED = "automargin_enabled"
-- Per book in the same way: how far to move the text down (negative: up), in
-- the units of KOReader's margins.
local SHIFT = "automargin_shift"
-- Per book in the same way: "top", "center" or "bottom".
local ALIGN = "automargin_align"
-- Per book: the last measurement or why it failed, the rendering it was made
-- on, and the page the user fitted the margins to.
local SAVED = "automargin"
-- The last measurement of any book, the guess for a newly opened one.
local LAST = "automargin_last"
-- The format of SAVED and LAST: change it when the measurement's fields change.
local FORMAT = 1
-- Where the text block starts and ends: the ascender line instead of the
-- midline (x-height), the descender line instead of the baseline.
local ASCENDER = "automargin_ascender"
local DESCENDER = "automargin_descender"
-- Debug: draw where the text block sits.
local GUIDES = "automargin_guides"

local AutoMargin = WidgetContainer:extend {
    name = "automargin",
    is_doc_only = true,
    enabled = false, -- for this book
    shift = 0, -- for this book
    align = "center", -- for this book
    measurement = nil, -- see automargin/measure
    measured_hash = nil, -- the rendering the measurement was made on, nil for a guess
    error = nil, -- why the last measurement failed
    page_xp = nil, -- the page to measure, nil for sample pages
    fit = nil, -- the margins last given to crengine, see fitFor
    remeasuring = false,
}

local ALIGNMENTS = { top = _("Top"), center = _("Center"), bottom = _("Bottom") }
local FIT_PAGE_HELP = _(
    "Fits the margins of every page to the text on this one, instead of working them out from the whole book. Use it on a page full of regular text."
)

local function defaultShift()
    return G_reader_settings:readSetting(SHIFT) or 0
end

local function defaultAlign()
    return G_reader_settings:readSetting(ALIGN) or "center"
end

-- A saved measurement in the current format, or nil.
local function readSaved(settings, key)
    local saved = settings:readSetting(key)
    if type(saved) == "table" and saved.version == FORMAT then return saved end
end

function AutoMargin:init()
    self:onDispatcherRegisterActions()
    if not self.ui.rolling then return end
    self.ui.menu:registerToMainMenu(self)
    self.ui.view:registerViewModule("automargin", self) -- see paintTo

    local doc_settings = self.ui.doc_settings
    if doc_settings:has(ENABLED) then
        self.enabled = doc_settings:isTrue(ENABLED)
    else
        self.enabled = G_reader_settings:isTrue(ENABLED)
    end
    self.shift = doc_settings:readSetting(SHIFT) or defaultShift()
    self.align = doc_settings:readSetting(ALIGN) or defaultAlign()

    -- With a saved measurement, the book's first render is already fitted. A
    -- new book is fitted with the last book's measurement, checked after the
    -- first render: only a wrong guess renders it again.
    local saved = readSaved(doc_settings, SAVED) or readSaved(G_reader_settings, LAST) or {}
    self.measurement, self.measured_hash, self.error, self.page_xp = saved.m, saved.hash, saved.error, saved.page_xp

    self:wrapSetPageMargins()

    -- ReaderRolling runs updatePos after every re-render, and once between
    -- ReaderReady and the first paint. Fitting before it checks the rendering
    -- means the extra render a new measurement needs is handled with the first
    -- one: a single DocumentRerendered and a single paint.
    local rolling = self.ui.rolling
    local updatePos = rolling.updatePos
    rolling.updatePos = function(this, ...)
        self:remeasure()
        return updatePos(this, ...)
    end
end

-- The gap from the sides of the screen to the text, for "top" and "bottom":
-- the average of the left and right margins.
local function sideGap(left, right)
    return math.floor((left + right) / 2)
end

-- Every margin change goes through the document's setPageMargins: the user's,
-- status bar changes, and other plugins' wrappers around ReaderTypeset.
-- Those may add to the top margin, which is only known once it's set: if the
-- reserve changed, the margins are fitted and set again. crengine doesn't
-- re-render for the margins that didn't stay.
-- Setting up KOReader's call cache again, as other plugins may, rebuilds the
-- document's methods from CreDocument, so wrap it again then.
function AutoMargin:wrapSetPageMargins()
    local doc = self.ui.document
    local setPageMargins, setupCallCache = doc.setPageMargins, doc.setupCallCache
    local function wrapped(this, left, top, right, bottom)
        local user = { top = top, bottom = bottom, side = sideGap(left, right) }
        local fit = self:fitFor(user, self.fit and self.fit.reserved or 0)
        setPageMargins(this, left, fit.top, right, fit.bottom)
        local reserved = this:getPageMargins().top - fit.top
        if reserved ~= fit.reserved then
            fit = self:fitFor(user, reserved)
            setPageMargins(this, left, fit.top, right, fit.bottom)
        end
        self.fit = fit
    end
    doc.setPageMargins = wrapped
    doc.setupCallCache = function(this, ...)
        setupCallCache(this, ...)
        if this.setPageMargins ~= wrapped then self:wrapSetPageMargins() end
    end
end

function AutoMargin:isEnabled()
    return self.enabled
end

function AutoMargin:onSaveSettings()
    if not self.ui.rolling then return end
    self.ui.doc_settings:saveSetting(ENABLED, self.enabled)
    self.ui.doc_settings:saveSetting(SHIFT, self.shift)
    self.ui.doc_settings:saveSetting(ALIGN, self.align)
end

function AutoMargin:isActive()
    return self:isEnabled() and self.ui.view.view_mode == "page"
end

--- The margins to give crengine for the ones the user set: fitted when active
-- and measured.
-- @tparam table user {top, bottom, side} the user set, side as in sideGap
-- @int reserved space other plugins add to the top margin, e.g. ZenOS for its status bar
-- @treturn table user; reserved; layout: see automargin/layout, nil if not
--   fitted; top, bottom: the margins to give
function AutoMargin:fitFor(user, reserved)
    local m = self.measurement
    local layout
    if self:isActive() and m then
        layout = Layout.compute(self:geometry(m, user.top, user.bottom, user.side, reserved))
    end
    return {
        user = user,
        reserved = reserved,
        layout = layout,
        top = layout and layout.top or user.top,
        bottom = layout and layout.bottom or user.bottom,
    }
end

-- The page geometry for a measurement and crengine margins, as automargin/layout takes it.
function AutoMargin:geometry(m, top, bottom, side, reserved)
    local footer = self.ui.view.footer
    return {
        screen_h = Screen:getHeight(),
        top = top,
        bottom = bottom,
        header = self.ui.document:getHeaderHeight() + reserved,
        bar = footer.reclaim_height and 0 or footer:getHeight(),
        line = m.L,
        top_off = G_reader_settings:isTrue(ASCENDER) and m.a_off or m.x_off,
        bottom_off = G_reader_settings:isTrue(DESCENDER) and m.d_off or m.b_off,
        align = self.align,
        side = side,
        shift = Screen:scaleBySize(self.shift),
    }
end

-- Debug guides, drawn over the page as a ReaderView module. They use the
-- margins crengine has now, so with AutoMargin off they show the uncentered
-- text block.
function AutoMargin:paintTo(bb, x, y)
    local m, fit = self.measurement, self.fit
    if not (G_reader_settings:isTrue(GUIDES) and m and fit and self.ui.view.view_mode == "page") then return end
    local margins = self.ui.document:getPageMargins()
    local g = self:geometry(m, margins.top - fit.reserved, margins.bottom, fit.user.side, fit.reserved)
    local gaps = Layout.gaps(g)
    local w = Screen:getWidth()
    local function line(row, color)
        bb:paintRect(x, y + row, w, 1, color)
    end
    -- The page area: the margins given to crengine.
    line(g.header + g.top, Blitbuffer.COLOR_GRAY)
    line(g.screen_h - g.bottom - 1, Blitbuffer.COLOR_GRAY)
    -- Just outside the text block: above the first line, below the last one.
    line(gaps.top - 1, Blitbuffer.COLOR_BLACK)
    line(g.screen_h - gaps.bottom, Blitbuffer.COLOR_BLACK)
end

-- Measures the book if it was re-rendered since the last measurement, and
-- re-fits the page area if the result changed.
function AutoMargin:remeasure()
    local doc = self.ui.document
    if self.remeasuring or not (self:isActive() and self.fit) then return end
    if doc:getDocumentRenderingHash(false) == self.measured_hash then return end

    -- If the fitted page can't be measured, sample pages are. If the book
    -- can't be measured, the user's margins are used as they are.
    local w, h = Screen:getWidth(), Screen:getHeight()
    local m, why
    if self.page_xp then
        m, why = Measure.page(doc, w, h, self.page_xp)
    end
    if not m then
        m, why = Measure.sample(doc, w, h)
    end
    self:useMeasurement(m, why)
end

-- Fits the page area to a measurement, or to the user's margins if there is
-- none, and saves it with the rendering it was made on.
function AutoMargin:useMeasurement(measurement, why)
    local doc = self.ui.document
    self.measurement, self.error = measurement, why
    local fit = self:fitFor(self.fit.user, self.fit.reserved)
    if fit.top == self.fit.top and fit.bottom == self.fit.bottom then
        self.fit = fit -- the same margins, but maybe new gaps for "Show measurements"
    else
        -- ReaderTypeset's UpdatePos runs updatePos, which would measure again.
        self.remeasuring = true
        self:reapply()
        self.remeasuring = false
        doc:getCurrentPos() -- render now, so updatePos sees the new rendering
    end
    self.measured_hash = doc:getDocumentRenderingHash(false)
    self:save()
end

function AutoMargin:save()
    local m = self.measurement
    self.ui.doc_settings:saveSetting(SAVED, {
        version = FORMAT,
        hash = self.measured_hash,
        m = m,
        error = self.error,
        page_xp = self.page_xp,
    })
    -- A page the user fitted to isn't a guess for other books.
    if m and not self.page_xp then G_reader_settings:saveSetting(LAST, { version = FORMAT, m = m }) end
end

-- Hands the user's margins to crengine again, through ReaderTypeset, whose
-- UpdatePos re-renders if needed and measures (see init). Other plugins'
-- wrappers around ReaderTypeset need it to go through there.
function AutoMargin:reapply()
    if not self.fit then return end -- not a crengine document, or not set up yet
    self.ui.typeset:onSetPageMargins(self.ui.typeset.unscaled_margins)
    -- Highlight boxes are cached in screen coordinates. A re-render clears
    -- them, but a change that keeps top + bottom doesn't re-render.
    self.ui.view:resetHighlightBoxesCache()
end

function AutoMargin:onChangeViewMode()
    self:reapply()
end

-- enabled: true or false to turn it on or off, nil to flip it.
function AutoMargin:onToggleAutoMargin(enabled)
    if not self.ui.rolling then return end
    if enabled == nil then enabled = not self.enabled end
    if enabled ~= self.enabled then
        self.enabled = enabled
        -- Measure sample pages as they are now, so that after layout changes
        -- made while it was off, fitting takes a single render.
        if enabled then self:measureSamplePages() end
        self:reapply()
    end
    -- Why is in Debug › Show measurements.
    Notification:notify(
        not self.enabled and _("AutoMargin off")
            or self.error and _("AutoMargin couldn't measure this book")
            or _("AutoMargin on")
    )
    return true
end

function AutoMargin:onDispatcherRegisterActions()
    Dispatcher:registerAction("automargin_toggle", {
        category = "none",
        event = "ToggleAutoMargin",
        title = _("Toggle AutoMargin"),
        rolling = true,
    })
    Dispatcher:registerAction("automargin_enable", {
        category = "none",
        event = "ToggleAutoMargin",
        arg = true,
        title = _("Enable AutoMargin"),
        rolling = true,
    })
    Dispatcher:registerAction("automargin_disable", {
        category = "none",
        event = "ToggleAutoMargin",
        arg = false,
        title = _("Disable AutoMargin"),
        rolling = true,
    })
    Dispatcher:registerAction("automargin_fit_page", {
        category = "none",
        event = "AutoMarginFitPage",
        title = _("AutoMargin: Fit margins to current page"),
        rolling = true,
    })
end

function AutoMargin:addToMainMenu(menu_items)
    menu_items.automargin = {
        text = _("AutoMargin"),
        sorting_hint = "typeset",
        sub_item_table = {
            {
                text_func = function()
                    return G_reader_settings:isTrue(ENABLED) and _("Enabled") .. "   ★" or _("Enabled")
                end,
                checked_func = function()
                    return self:isEnabled()
                end,
                callback = function()
                    self:onToggleAutoMargin()
                end,
                hold_callback = function(touchmenu_instance)
                    self:showDefaultDialog(touchmenu_instance)
                end,
            },
            {
                text_func = function()
                    local text = T(_("Shift: %1"), self.shift > 0 and "+" .. self.shift or self.shift)
                    return self.shift == defaultShift() and text .. "   ★" or text
                end,
                help_text = _("Moves the text down, or up with a negative value, in the same units as the margins."),
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    self:showShiftDialog(touchmenu_instance)
                end,
                hold_callback = function(touchmenu_instance)
                    self:showShiftDialog(touchmenu_instance, true)
                end,
            },
            {
                text_func = function()
                    return T(_("Alignment: %1"), ALIGNMENTS[self.align])
                end,
                help_text = _(
                    "Centers the text, or aligns it to the top or bottom of the page with the gap there matching the gap at the sides."
                ),
                sub_item_table = {
                    self:alignItem("top"),
                    self:alignItem("center"),
                    self:alignItem("bottom"),
                },
                separator = true,
            },
            {
                text_func = function()
                    return G_reader_settings:isTrue(ASCENDER) and _("Top edge: ascender") or _("Top edge: midline")
                end,
                help_text = _(
                    "Where the text starts, for the gap above it: the midline, at the top of letters such as x, or the ascender line, at the top of letters such as h and l."
                ),
                sub_item_table = {
                    self:edgeItem(_("Midline"), ASCENDER, false),
                    self:edgeItem(_("Ascender"), ASCENDER, true),
                },
            },
            {
                text_func = function()
                    return G_reader_settings:isTrue(DESCENDER) and _("Bottom edge: descender")
                        or _("Bottom edge: baseline")
                end,
                help_text = _(
                    "Where the text ends, for the gap below it: the baseline, at the bottom of letters such as x, or the descender line, at the bottom of letters such as g and p."
                ),
                sub_item_table = {
                    self:edgeItem(_("Baseline"), DESCENDER, false),
                    self:edgeItem(_("Descender"), DESCENDER, true),
                },
            },
            {
                text = _("Fit margins to current page"),
                enabled_func = function()
                    return self:isActive()
                end,
                callback = function()
                    self:onAutoMarginFitPage()
                end,
                hold_callback = function(touchmenu_instance)
                    self:showFitPageHelp(touchmenu_instance)
                end,
                help_text = FIT_PAGE_HELP, -- shown instead while it's disabled
                separator = true,
            },
            {
                text = _("Debug"),
                sub_item_table = {
                    {
                        text = _("Show measurements"),
                        keep_menu_open = true,
                        callback = function()
                            UIManager:show(InfoMessage:new { text = self:describe(), show_icon = false })
                        end,
                    },
                    {
                        text = _("Show guide lines"),
                        help_text = _(
                            "Black lines: just outside the text block on a full page of text, above the first line's top edge and below the last line's bottom edge. The gap from the top of the screen to the top one should equal the gap from the bottom one to the bottom of the screen. Aligned to the top or bottom, the gap on that side should equal the gap at the sides instead.\n\nGray lines: the text area, inside the margins."
                        ),
                        checked_func = function()
                            return G_reader_settings:isTrue(GUIDES)
                        end,
                        callback = function()
                            G_reader_settings:flipNilOrFalse(GUIDES)
                            UIManager:setDirty(self.ui.dialog, "ui")
                        end,
                    },
                },
            },
            {
                text = _("Check for updates"),
                keep_menu_open = true,
                callback = function()
                    require("automargin/updateui").check()
                end,
            },
        },
    }
end

-- If the page can't be measured, the book's measurement stays.
function AutoMargin:onAutoMarginFitPage()
    if not self:isActive() then
        Notification:notify(self:isEnabled() and _("AutoMargin only works in page mode") or _("AutoMargin off"))
        return true
    end
    local xp = self.ui.document:getXPointer()
    local m, why = Measure.page(self.ui.document, Screen:getWidth(), Screen:getHeight(), xp)
    if m then
        self.page_xp = xp
        self:useMeasurement(m)
        Notification:notify(_("Margins fitted to this page"))
    else
        Notification:notify(T(_("This page couldn't be measured: %1."), why))
    end
    return true
end

-- Forgets the page the margins were fitted to, if any, and measures sample
-- pages.
function AutoMargin:measureSamplePages()
    self.page_xp, self.measured_hash = nil, nil
    self:remeasure()
end

-- Explains Fit margins to current page and, while the margins are fitted to a
-- page, offers to go back to sample pages.
function AutoMargin:showFitPageHelp(touchmenu_instance)
    if not self.page_xp then
        UIManager:show(InfoMessage:new { text = FIT_PAGE_HELP })
        return
    end
    UIManager:show(ConfirmBox:new {
        text = FIT_PAGE_HELP
            .. "\n\n"
            .. _("The margins are manually fitted to a specific page. Reset them to automatically fit the book?"),
        ok_text = _("Reset"),
        ok_callback = function()
            touchmenu_instance:closeMenu()
            self:measureSamplePages()
            Notification:notify(self.error and _("AutoMargin couldn't measure this book") or _("Margins reset"))
        end,
    })
end

-- A choice for an edge of the text block: the ascender or descender line
-- (value true), or the midline or baseline.
function AutoMargin:edgeItem(text, setting, value)
    return {
        text = text,
        radio = true,
        checked_func = function()
            return G_reader_settings:isTrue(setting) == value
        end,
        callback = function()
            G_reader_settings:saveSetting(setting, value)
            self:reapply()
        end,
    }
end

-- An alignment for this book; long-press makes it the default (★) for newly
-- opened books.
function AutoMargin:alignItem(align)
    return {
        text_func = function()
            return align == defaultAlign() and ALIGNMENTS[align] .. "   ★" or ALIGNMENTS[align]
        end,
        radio = true,
        checked_func = function()
            return self.align == align
        end,
        callback = function()
            self.align = align
            self:reapply()
        end,
        hold_callback = function(touchmenu_instance)
            G_reader_settings:saveSetting(ALIGN, align)
            touchmenu_instance:updateItems()
        end,
    }
end

-- Long-press on "Enabled", as for KOReader's own per-book settings.
function AutoMargin:showDefaultDialog(touchmenu_instance)
    local enabled = G_reader_settings:isTrue(ENABLED)
    local function setDefault(value)
        G_reader_settings:saveSetting(ENABLED, value)
        if touchmenu_instance then touchmenu_instance:updateItems() end
    end
    UIManager:show(MultiConfirmBox:new {
        text = enabled
                and _(
                    "The default (★) for newly opened books is to center the text with AutoMargin.\n\nWould you like to change it?"
                )
            or _(
                "The default (★) for newly opened books is not to center the text with AutoMargin.\n\nWould you like to change it?"
            ),
        choice1_text_func = function()
            return enabled and _("Disable") or _("Disable") .. " (★)"
        end,
        choice1_callback = function()
            setDefault(false)
        end,
        choice2_text_func = function()
            return enabled and _("Enable") .. " (★)" or _("Enable")
        end,
        choice2_callback = function()
            setDefault(true)
        end,
    })
end

-- Sets the shift for this book, or the default (★) for newly opened books.
function AutoMargin:showShiftDialog(touchmenu_instance, as_default)
    UIManager:show(SpinWidget:new {
        title_text = as_default and _("Default shift for new books (★)") or _("Shift"),
        info_text = _("Positive values move the text down, negative values up."),
        value = as_default and defaultShift() or self.shift,
        value_min = -100,
        value_max = 100,
        value_hold_step = 10,
        default_value = as_default and 0 or defaultShift(),
        callback = function(spin)
            if as_default then
                G_reader_settings:saveSetting(SHIFT, spin.value)
            else
                self.shift = spin.value
                self:reapply()
            end
            touchmenu_instance:updateItems()
        end,
    })
end

function AutoMargin:describe()
    if not self:isEnabled() then return _("AutoMargin is off for this book.") end
    if self.ui.view.view_mode ~= "page" then return _("AutoMargin only works in page mode.") end
    local m, l = self.measurement, self.fit and self.fit.layout
    if not (m and l) then
        return self.error and T(_("This book couldn't be measured: %1."), self.error)
            or _("This book hasn't been measured yet.")
    end
    local lines = {
        T(_("Line height: %1 px, %2 lines a page"), m.L, l.lines),
        T(_("Ascender to descender: rows %1–%2"), m.a_off, m.d_off - 1),
        T(_("x-height to baseline: rows %1–%2"), m.x_off, m.b_off - 1),
        T(_("Gap at the sides: %1 px"), self.fit.user.side),
        T(_("Gap above: %1 → %2 px"), l.before.top, l.after.top),
        T(_("Gap below: %1 → %2 px"), l.before.bottom, l.after.bottom),
        T(_("Measured in %1 ms"), math.floor(m.ms + 0.5)),
    }
    if l.clamped then
        table.insert(
            lines,
            _("The status bar or the edge of the screen limits how far the text can move, so it's only partly aligned.")
        )
    end
    if m.spaced then
        table.insert(
            lines,
            _(
                "There is space between paragraphs, so pages can't be centered exactly. To remove it: Style tweaks › Paragraphs › Spacing between paragraphs › No spacing between paragraphs."
            )
        )
    end
    return table.concat(lines, "\n")
end

return AutoMargin
