-- Fit margins to current page measures the current page instead of sample pages.
local H = require("harness").setup()
local test, eq = H.test, H.eq

G_reader_settings:makeTrue("automargin_enabled")
G_reader_settings:makeFalse("cre_partial_rerendering")
-- Sampling skips the foreword's larger text: the pages at 50 % and 25 % agree.
local book = H.writeProse("fitpage.html", { foreword = "font-size: 150%" })
local reader = H.reader(book)
local sampled = reader.automargin.measurement.L
local font_size = reader.document.configurable.font_size

test("it fits the book to the current page", function()
    H.send(reader, "GotoPage", 2)
    H.menuItem(reader, "Fit margins to current page").callback()
    H.drain()
    local L = reader.automargin.measurement.L
    assert(L > sampled, ("line height %d, sampled %d"):format(L, sampled))
    local gaps = assert(H.observedGaps(reader), "not a full page")
    local l = reader.automargin.fit.layout
    eq(l.after.top, gaps.top, "top gap")
    eq(l.after.bottom, gaps.bottom, "bottom gap")
    eq(sampled, G_reader_settings:readSetting("automargin_last").m.L, "guess for other books")
end)

test("the measurement is kept when the book is opened again", function()
    local L = reader.automargin.measurement.L
    H.resetCounts()
    reader = H.reader(book)
    eq(L, reader.automargin.measurement.L, "line height")
    eq(0, H.count.samples, "samplings")
end)

test("a layout change measures the same page again", function()
    local L = reader.automargin.measurement.L
    H.send(reader, "GotoPage", math.floor(reader.document:getPageCount() / 2))
    H.resetCounts()
    H.send(reader, "SetFontSize", reader.document.configurable.font_size + 4)
    assert(reader.automargin.measurement.L > L, "not measured again")
    eq(0, H.count.samples, "samplings")
    local body = H.Measure.sample(reader.document, H.Screen:getWidth(), H.Screen:getHeight())
    assert(reader.automargin.measurement.L > body.L, "measured a body page, not the chosen one")
end)

test("turning it off and on measures sample pages", function()
    H.resetCounts()
    H.send(reader, "ToggleAutoMargin", false)
    H.send(reader, "ToggleAutoMargin", true)
    eq(1, H.count.samples, "samplings")
    local body = H.Measure.sample(reader.document, H.Screen:getWidth(), H.Screen:getHeight())
    eq(body.L, reader.automargin.measurement.L, "line height")
end)

test("the dispatcher action fits the book to the current page", function()
    local L = reader.automargin.measurement.L
    H.send(reader, "GotoPage", 2)
    H.send(reader, "AutoMarginFitPage")
    assert(reader.automargin.measurement.L > L, "still the sampled line height")
end)

test("long-press resets it to sample pages", function()
    H.resetCounts()
    H.menuItem(reader, "Fit margins to current page").hold_callback { closeMenu = function() end }
    local box = H.UIManager._window_stack[#H.UIManager._window_stack].widget
    box.ok_callback()
    H.UIManager:close(box)
    H.drain()
    eq(1, H.count.samples, "samplings")
    local body = H.Measure.sample(reader.document, H.Screen:getWidth(), H.Screen:getHeight())
    eq(body.L, reader.automargin.measurement.L, "line height")
end)

test("a page that can't be measured keeps the measurement", function()
    -- At the first font size, the last page is a few lines.
    H.send(reader, "SetFontSize", font_size)
    local m = reader.automargin.measurement
    H.send(reader, "GotoPage", reader.document:getPageCount())
    H.send(reader, "AutoMarginFitPage")
    eq(m, reader.automargin.measurement, "measurement")
    eq(nil, reader.automargin.page_xp, "fitted page")
end)

test("a layout change measures sample pages if the fitted page can't be measured", function()
    reader.automargin.page_xp = reader.document:getXPointer()
    local page = H.Measure.page
    ---@diagnostic disable-next-line: duplicate-set-field
    H.Measure.page = function()
        return nil, "too few body lines"
    end
    H.resetCounts()
    H.send(reader, "SetFontSize", font_size + 2)
    H.Measure.page = page
    eq(1, H.count.samples, "samplings")
    local body = H.Measure.sample(reader.document, H.Screen:getWidth(), H.Screen:getHeight())
    eq(body.L, reader.automargin.measurement.L, "line height")
end)

H.closeReader()
H.finish()
