// Store only Safari window IDs. URLs, titles and page contents stay in Safari.
const pending = new Set();
const originKey = id => "source-" + id;

async function toggleWindow(tab) {
    const source = await browser.windows.get(tab.windowId);
    const returning = source.type === "popup";
    const key = originKey(source.id);
    if (returning) {
        const originalId = (await browser.storage.session.get(key))[key];
        if (Number.isInteger(originalId)) {
            const original = await browser.windows.get(originalId).catch(() => null);
            if (original && original.type === "normal" && original.incognito === source.incognito) {
                await browser.tabs.move(tab.id, { windowId: originalId, index: -1 });
                await browser.tabs.update(tab.id, { active: true });
                await browser.windows.update(originalId, { focused: true });
                return;
            }
        }
    }

    const type = returning ? "normal" : "popup";
    const created = await browser.windows.create({ type, tabId: tab.id, incognito: source.incognito });
    const moved = await browser.tabs.get(tab.id);
    if (moved.windowId !== created.id) {
        // Older Safari versions can ignore tabId. Move the existing tab without
        // reloading its URL or closing any other tab in the destination.
        await browser.tabs.move(tab.id, { windowId: created.id, index: 0 });
    }
    if (!returning) await browser.storage.session.set({ [originKey(created.id)]: source.id });
    await browser.tabs.update(tab.id, { active: true });
}

browser.windows.onRemoved.addListener(id => browser.storage.session.remove(originKey(id)));
browser.action.onClicked.addListener(async tab => {
    if (!Number.isInteger(tab.id) || pending.has(tab.id)) return;
    pending.add(tab.id);
    try {
        await toggleWindow(tab);
        await browser.action.setBadgeText({ text: "" });
    } catch (error) {
        await browser.action.setBadgeText({ text: "!" });
        console.error("Safari could not move this tab into the requested window.", error);
    } finally {
        pending.delete(tab.id);
    }
});
