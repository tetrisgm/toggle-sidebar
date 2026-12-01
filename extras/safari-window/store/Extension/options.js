const checkbox = document.getElementById("automatic");
const status = document.getElementById("status");
async function loadPreference() {
    const { automatic = true } = await browser.storage.local.get("automatic");
    checkbox.checked = automatic;
    checkbox.disabled = false;
}
const supportsTransfer = typeof browser.tabs.move === "function";
document.getElementById("live-controls").hidden = !supportsTransfer;
document.getElementById("fresh-controls").hidden = supportsTransfer;
document.getElementById("fresh-window").onsubmit = async event => {
    event.preventDefault();
    const submit = event.submitter;
    submit.disabled = true;
    try {
        const url = new URL(document.getElementById("address").value);
        if (!["http:", "https:"].includes(url.protocol)) throw new Error();
        const source = await browser.windows.getCurrent();
        const created = await browser.windows.create({ type: "popup", url: url.href, incognito: source.incognito });
        await browser.storage.session.set({ ["source-" + created.id]: { fresh: true } });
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
