// Only a new normal window can enter this path. Safari can publish its tabs after
// the window event, so re-read its membership once the initial events settle.
browser.windows.onCreated.addListener(win => {
    if (typeof browser.tabs.move !== "function") return;
    if (win.type !== "normal" || creatingRegular || restoredWindows.has(win.id)) return;
    setTimeout(async () => {
        try {
            const { automatic = true } = await browser.storage.local.get("automatic");
            if (!automatic || restoredWindows.has(win.id)) return;
            const tabs = await browser.tabs.query({ windowId: win.id });
            if (tabs.length !== 1 || !tabs[0].active) return;
            const current = await browser.windows.get(win.id);
            if (current.type === "normal" && current.focused && !restoredWindows.has(win.id)) {
                await toggleTab(tabs[0]);
            }
        } catch {
            // Safari can close a new window before its tabs are available.
        }
    }, 300);
});
