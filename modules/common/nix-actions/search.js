// Runs inside search.nixos.org in the Nix Actions window: a "Temp app" button on every package.
// The page is an Elm app that breaks when its own elements get extra children, so each button
// lives in a shadow root around the title. The page cannot see or press it from there.
(() => {
    const LINK = 'a[href^="#show="]';
    const STYLE = `
        button {
            margin-left: .75em; padding: .25em .9em; vertical-align: middle; cursor: pointer;
            font: 600 14px sans-serif; color: var(--text-color, inherit);
            background: var(--button-background, #f5f5f5);
            border: 1px solid var(--button-border-color, #d4d4d4); border-radius: 99px;
        }
        button:hover { background: var(--button-hover-background, #ebebeb); }
        button:disabled { opacity: .6; cursor: default; }
        button[hidden] { display: none; }`;
    const buttons = new Map();
    const busy = new Set();
    const packageOf = title => decodeURIComponent(title.querySelector(LINK)?.getAttribute('href').slice(6) ?? '');

    // The page reuses its elements for other results, so what a button stands for is read anew each time.
    const refresh = () => {
        for (const title of document.querySelectorAll('.search-result-title')) {
            if (buttons.has(title) || !title.querySelector(LINK))
                continue;
            const root = title.attachShadow({mode: 'closed'});
            const style = document.createElement('style');
            const button = document.createElement('button');
            style.textContent = STYLE;
            button.title = 'Try it without installing it';
            button.addEventListener('click', event => {
                event.stopPropagation();
                if (event.isTrusted)
                    window.webkit.messageHandlers.tempApp.postMessage(packageOf(title));
            });
            root.append(style, document.createElement('slot'), button);
            buttons.set(title, button);
        }
        for (const [title, button] of buttons) {
            if (!title.isConnected) {
                buttons.delete(title);
                continue;
            }
            const name = packageOf(title);
            button.hidden = !name;
            button.disabled = busy.has(name);
            button.textContent = busy.has(name) ? 'Getting it ready…' : 'Temp app';
        }
    };

    globalThis.noidTempApp = (name, isBusy) => {
        busy[isBusy ? 'add' : 'delete'](name);
        refresh();
    };
    new MutationObserver(refresh).observe(document.documentElement, {childList: true, subtree: true, attributes: true, attributeFilter: ['href']});
    refresh();
})();
