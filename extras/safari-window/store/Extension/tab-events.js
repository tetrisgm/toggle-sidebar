// Open rails subscribe to their own Safari window. Closed rails do no work.
browser.runtime.onConnect.addListener(port => {
    if (port.name !== "minimal-tab-list" || port.sender?.frameId !== 0 || !port.sender.tab) return;
    const windowId = port.sender.tab.windowId;
    const subscriptions = [];
    function watch(event, getWindow) {
        if (!event) return;
        const listener = (...args) => {
            if (getWindow(...args) === windowId) port.postMessage("changed");
        };
        event.addListener(listener);
        subscriptions.push(() => event.removeListener(listener));
    }
    watch(browser.tabs.onCreated, tab => tab.windowId);
    watch(browser.tabs.onRemoved, (_, info) => info.windowId);
    watch(browser.tabs.onActivated, info => info.windowId);
    watch(browser.tabs.onMoved, (_, info) => info.windowId);
    watch(browser.tabs.onAttached, (_, info) => info.newWindowId);
    watch(browser.tabs.onDetached, (_, info) => info.oldWindowId);
    watch(browser.tabs.onUpdated, (_, changes, tab) => changes.title !== undefined ? tab.windowId : undefined);
    port.onDisconnect.addListener(() => subscriptions.forEach(remove => remove()));
    port.postMessage("changed");
});
