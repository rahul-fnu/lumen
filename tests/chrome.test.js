const { test } = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");
const script = fs.readFileSync(`${__dirname}/../src/extensions/chrome/chrome.js`, "utf8");

function fixture() {
    const closed = [];
    const tabs = [101, 102].map(id => ({ id, close: () => closed.push(id) }));
    tabs.id = () => tabs.map(tab => tab.id);
    tabs.url = () => tabs.map(tab => `https://example.org/${tab.id}`);
    tabs.title = () => tabs.map(tab => `Page ${tab.id}`);
    const win = { id: () => 3, mode: () => "normal", tabs, givenName: () => "", name: () => "Work" };
    const windows = [win, { mode: () => "incognito" }];
    const chrome = { windows: () => windows, running: () => true, activate() {} };
    const context = vm.createContext({ Application: () => chrome });
    vm.runInContext(script, context);
    return { win, tabs, closed, run: (...args) => JSON.parse(context.run(args)) };
}

test("lists only regular windows and supports both Chrome tab naming APIs", () => {
    const { run, tabs } = fixture();
    assert.deepEqual(run("windows"), [{ windowId: "3", title: "Work", count: 2 }]);
    const original = run("tabs");
    assert.deepEqual(original.map(row => row.title), ["Page 101", "Page 102"]);
    tabs.name = tabs.title;
    delete tabs.title;
    assert.deepEqual(run("tabs"), original);
});

test("switch and close follow tab IDs, never stale positions", () => {
    const { run, win, tabs, closed } = fixture();
    const first = run("tabs")[0];
    tabs.reverse();
    run("focusTab", first.windowId, first.tabId);
    assert.equal(win.activeTabIndex, 2);
    run("closeTab", first.windowId, first.tabId);
    assert.deepEqual(closed, [101]);
    tabs.pop();
    assert.throws(() => run("closeTab", first.windowId, first.tabId), /moved or closed/);
    assert.deepEqual(closed, [101]);
});
