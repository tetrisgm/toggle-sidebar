const checkbox = document.getElementById("automatic");
const status = document.getElementById("status");
async function loadPreference() {
    const { automatic = true } = await browser.storage.local.get("automatic");
    checkbox.checked = automatic;
    checkbox.disabled = false;
}
async function runAction(action, url) {
    const [tab] = await browser.tabs.query({ active: true, currentWindow: true });
    if (!tab) throw new Error();
    const ok = await browser.runtime.sendMessage({ channel: "minimal-toolbar", action, tabId: tab.id, url });
    if (!ok) throw new Error();
}
document.getElementById("toggle").onclick = async () => {
    try {
        await runAction("toggle");
        window.close();
    } catch {
        status.textContent = "Safari couldn’t move this tab.";
    }
};
const supportsTransfer = typeof browser.tabs.move === "function";
document.getElementById("live-controls").hidden = !supportsTransfer;
document.getElementById("fresh-controls").hidden = supportsTransfer;
if (!supportsTransfer) {
    browser.tabs.query({ active: true, currentWindow: true }).then(([tab]) => {
        const input = document.getElementById("address");
        if (!input.value && /^https?:\/\//i.test(tab?.url ?? "")) input.value = tab.url;
    }).catch(() => {});
}
document.getElementById("fresh-window").onsubmit = async event => {
    event.preventDefault();
    const submit = event.submitter;
    submit.disabled = true;
    try {
        const url = new URL(document.getElementById("address").value);
        if (!["http:", "https:"].includes(url.protocol)) throw new Error();
        await runAction("fresh", url.href);
        status.textContent = "Compact window opened.";
    } catch {
        status.textContent = "Couldn’t open that address. Enter an HTTP or HTTPS website address.";
    } finally {
        submit.disabled = false;
    }
};
if (supportsTransfer) loadPreference().catch(() => { status.textContent = "Couldn’t load your preference."; });
checkbox.onchange = async () => {
    checkbox.disabled = true;
    try {
        await browser.storage.local.set({ automatic: checkbox.checked });
        status.textContent = "Saved";
    } catch {
        checkbox.checked = !checkbox.checked;
        status.textContent = "Couldn’t save your preference.";
    } finally {
        checkbox.disabled = false;
    }
};
