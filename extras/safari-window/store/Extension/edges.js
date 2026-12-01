(() => {
    let host, activeEdge, addressField, tabPort, generation = 0;
    const send = (action, id) => browser.runtime.sendMessage({ channel: "minimal-edges", action, id });
    function hide() {
        generation++;
        tabPort?.disconnect();
        tabPort = undefined;
        host?.remove();
        host = activeEdge = addressField = undefined;
    }
    async function show(edge) {
        hide();
        activeEdge = edge;
        const ticket = generation;
        const controls = await send(edge === "left" ? "list" : "top").catch(() => null);
        if (ticket !== generation || !controls) return;
        host = document.createElement("div");
        host.style.cssText = "all:initial!important;position:fixed!important;z-index:2147483647!important;top:0!important;left:0!important;";
        const root = host.attachShadow({ mode: "closed" });
        const style = document.createElement("style");
        style.textContent = `
            nav{color-scheme:light dark;background:Canvas;color:CanvasText;padding:4px;display:flex;
                box-shadow:0 2px 10px #0003;font:13px system-ui;gap:2px;max-height:96vh;overflow:auto}
            .left{flex-direction:column}.top{width:calc(100vw - 8px);align-items:center}
            .tab-row{display:flex;align-items:center}
            .tab-row .close{min-width:20px;padding:0;opacity:0}
            .tab-row:hover .close,.tab-row:focus-within .close{opacity:1}
            @media(hover:none){.tab-row .close{opacity:1}}
            form{display:flex;flex:1;min-width:0}input{font:inherit;color:CanvasText;background:Canvas;
                border:1px solid GrayText;border-radius:6px;padding:5px 8px;width:100%;min-width:0}
            button{font:inherit;color:inherit;background:none;border:0;border-radius:5px;
                min-width:32px;min-height:30px;cursor:pointer}
            button:hover,button[aria-current=true]{background:color-mix(in srgb,CanvasText 16%,Canvas)}
        `;
        const nav = document.createElement("nav");
        nav.className = edge;
        nav.setAttribute("aria-label", "Minimalism for Safari");
        function button(label, symbol, perform, parent = nav) {
            const b = document.createElement("button");
            b.title = label;
            b.setAttribute("aria-label", label);
            b.textContent = symbol;
            b.onclick = event => { if (event.isTrusted) Promise.resolve(perform()).catch(hide); };
            parent.append(b);
            return b;
        }
        if (edge === "left") {
            function render(tabs) {
                nav.replaceChildren();
                for (const tab of tabs) {
                    const row = document.createElement("div");
                    row.className = "tab-row";
                    nav.append(row);
                    const b = button(tab.title, Array.from(tab.title)[0], () => send("select", tab.id), row);
                    button("Close " + tab.title, "×", () => send("close", tab.id), row).className = "close";
                    b.setAttribute("aria-current", String(tab.active));
                    b.onauxclick = event => {
                        if (event.isTrusted && event.button === 1) {
                            event.preventDefault();
                            send("close", tab.id).catch(hide);
                        }
                    };
                }
                button("New tab", "+", () => send("new"));
            }
            render(controls);
            tabPort = browser.runtime.connect({ name: "minimal-tab-list" });
            let scheduled = false, revision = 0;
            tabPort.onMessage.addListener(() => {
                revision++;
                if (scheduled) return;
                scheduled = true;
                requestAnimationFrame(async () => {
                    scheduled = false;
                    if (generation !== ticket) return;
                    const requested = revision;
                    const tabs = await send("list").catch(() => null);
                    if (tabs && generation === ticket && requested === revision) render(tabs);
                });
            });
        } else {
            button("Back", "‹", () => history.back());
            button("Forward", "›", () => history.forward());
            button("Reload", "↻", () => location.reload());
            const form = document.createElement("form");
            const input = document.createElement("input");
            addressField = input;
            input.type = "text";
            input.inputMode = "url";
            input.setAttribute("aria-label", "Website address");
            input.autocomplete = "off";
            input.spellcheck = false;
            input.value = location.href;
            input.onfocus = () => input.select();
            input.oninput = () => input.setCustomValidity("");
            input.onkeydown = event => {
                if (event.key === "Escape") hide();
            };
            form.onsubmit = event => {
                event.preventDefault();
                if (!event.isTrusted) return;
                try {
                    const value = input.value.trim();
                    const url = new URL(/^https?:\/\//i.test(value) ? value : "https://" + value);
                    if (!value || url.username || url.password || /\s/.test(value) ||
                        (/^[a-z][a-z0-9+.-]*:/i.test(value) && !/^https?:\/\//i.test(value) &&
                         !/^[^/:]+:\d+(?:[/?#]|$)/.test(value))) throw new Error();
                    location.assign(url.href);
                } catch {
                    input.setCustomValidity("Enter an HTTP or HTTPS website address.");
                    input.reportValidity();
                }
            };
            form.append(input);
            nav.append(form);
            button("Close current tab", "×", () => send("close", controls.tabId));
            if (controls.canTransfer) {
                button("Return to Safari window", "Return to Safari", () => send("restore"));
            } else {
                button("Open a copy in a regular Safari window", "Open a copy in Safari", () => send("open-copy"));
            }
        }
        root.append(style, nav);
        document.documentElement.append(host);
        nav.addEventListener("pointerleave", () => {
            if (root.activeElement !== addressField || !addressField) hide();
        });
    }
    window.addEventListener("pointermove", event => {
        if (!event.isTrusted || event.pointerType === "touch" || host?.contains(event.target)) return;
        if (addressField && document.activeElement === host) return;
        const edge = event.clientX <= 3 ? "left" : event.clientY <= 3 ? "top" : undefined;
        if (edge !== activeEdge) {
            if (edge) show(edge);
            else hide();
        }
    }, { passive: true });
    document.addEventListener("visibilitychange", () => { if (document.hidden) hide(); });
    window.addEventListener("pagehide", hide);
})();
