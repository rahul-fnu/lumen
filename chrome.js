// JavaScript for Automation, executed by macOS, not inside a web page.
function run(argv) {
    const chrome = Application("com.google.Chrome");
    const action = argv[0];
    if (action === "newWindow" || action === "incognito" || action === "newTab") {
        chrome.activate();
        const windows = chrome.windows();
        if (action === "newTab" && windows.length && windows[0].mode() === "normal") {
            windows[0].tabs.push(chrome.Tab());
        } else {
            chrome.windows.push(chrome.Window({mode: action === "incognito" ? "incognito" : "normal"}));
        }
        return "[]";
    }
    const windows = chrome.running() ? chrome.windows() : [];
    if (action === "rename" || action === "current") {
        if (!windows.length || windows[0].mode() !== "normal") throw Error("No regular Chrome window is active.");
        if (action === "current") return JSON.stringify([windows[0].activeTab.url()]);
        windows[0].givenName = argv[1];
        return "[]";
    }
    const rows = [];
    for (let w = 0; w < windows.length; ++w) {
        const win = windows[w];
        if (win.mode() !== "normal") continue;
        const windowId = String(win.id());
        if (action === "windows") {
            rows.push({windowId, title: win.givenName() || win.name(), count: win.tabs.length});
        } else if (action === "tabs") {
            // Fetch properties in bulk; Chrome renamed "title" to "name".
            const tabs = win.tabs;
            const ids = tabs.id();
            const urls = tabs.url();
            const names = tabs.title ? tabs.title() : tabs.name();
            for (let i = 0; i < ids.length; ++i) {
                rows.push({windowId, tabId: String(ids[i]), title: names[i] || "", url: urls[i] || ""});
            }
        } else if (windowId === argv[1]) {
            if (action === "focusTab" || action === "closeTab") {
                const i = win.tabs.id().map(String).indexOf(argv[2]);
                if (i < 0) throw Error("Tab moved or closed. Refresh the list.");
                if (action === "closeTab") {
                    win.tabs[i].close();
                    return "[]";
                }
                win.activeTabIndex = i + 1;
            } else if (action !== "focusWindow") {
                throw Error("Unknown Chrome command.");
            }
            win.minimized = false;
            win.index = 1;
            chrome.activate();
            return "[]";
        }
    }
    if (action !== "tabs" && action !== "windows") throw Error("Window closed. Refresh the list.");
    return JSON.stringify(rows);
}
