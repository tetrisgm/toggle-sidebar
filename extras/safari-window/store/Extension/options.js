const checkbox = document.getElementById("automatic");
const status = document.getElementById("status");
async function loadPreference() {
    const { automatic = true } = await browser.storage.local.get("automatic");
    checkbox.checked = automatic;
    checkbox.disabled = false;
}
loadPreference().catch(() => { status.textContent = "Couldn’t load your preference."; });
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
