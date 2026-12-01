(() => {
    let host, activeEdge, generation = 0;
    const send = (action, id) => browser.runtime.sendMessage({ channel: "minimal-edges", action, id });
    function hide() {
        generation++;
        host?.remove();
        host = activeEdge = undefined;
    }
    async function show(edge) {
        hide();
        activeEdge = edge;
        const ticket = generation;
        const tabs = await send("list").catch(() => null);
        if (ticket !== generation || !Array.isArray(tabs)) return;
        host = document.createElement("div");
        host.style.cssText = "all:initial!important;position:fixed!important;z-index:2147483647!important;top:0!important;left:0!important;";
        const root = host.attachShadow({ mode: "closed" });
        const style = document.createElement("style");
        style.textContent = `
            nav{color-scheme:light dark;background:Canvas;color:CanvasText;padding:4px;display:flex;
                box-shadow:0 2px 10px #0003;font:13px system-ui;gap:2px;max-height:96vh;overflow:auto}
            .left{flex-direction:column}.top{width:max-content}
            button{font:inherit;color:inherit;background:none;border:0;border-radius:5px;
                min-width:32px;min-height:30px;cursor:pointer}
            button:hover,button[aria-current=true]{background:color-mix(in srgb,CanvasText 16%,Canvas)}
        `;
        const nav = document.createElement("nav");
        nav.className = edge;
        nav.setAttribute("aria-label", "Minimalism for Safari");
        function button(label, symbol, action, id) {
            const b = document.createElement("button");
            b.title = label;
            b.setAttribute("aria-label", label);
            b.textContent = symbol;
            b.onclick = event => { if (event.isTrusted) send(action, id).catch(hide); };
            nav.append(b);
            return b;
        }
        if (edge === "left") {
            for (const tab of tabs) {
                const b = button(tab.title, Array.from(tab.title)[0], "select", tab.id);
                b.setAttribute("aria-current", String(tab.active));
                b.onauxclick = event => {
                    if (event.isTrusted && event.button === 1) {
                        event.preventDefault();
                        send("close", tab.id).then(() => show(edge)).catch(hide);
                    }
                };
            }
            button("New tab", "+", "new");
        } else {
            button("Return to Safari window", "Return to Safari window", "restore");
        }
        root.append(style, nav);
        document.documentElement.append(host);
        nav.addEventListener("pointerleave", hide);
    }
    window.addEventListener("pointermove", event => {
        if (!event.isTrusted || event.pointerType === "touch" || host?.contains(event.target)) return;
        const edge = event.clientX <= 3 ? "left" : event.clientY <= 3 ? "top" : undefined;
        if (edge !== activeEdge) {
            if (edge) show(edge);
            else hide();
        }
    }, { passive: true });
    window.addEventListener("pagehide", hide);
})();
