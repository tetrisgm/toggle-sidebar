const launchButton = document.querySelector("button.open-preferences");

function show(enabled) {
    document.body.classList.toggle("state-on", enabled);
    document.body.classList.toggle("state-off", !enabled);
    launchButton.textContent = enabled ? "Open Safari" : "Open Safari Extensions";
}

launchButton.addEventListener("click", () => {
    const action = document.body.classList.contains("state-on") ? "open-safari" : "open-preferences";
    webkit.messageHandlers.controller.postMessage(action);
});
