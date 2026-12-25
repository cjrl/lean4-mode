// Keyboard layer for the Lean infoview (lean4-infoview.el).
//
// A "cursor" moves over the infoview's interactive terms (the elements
// that show a type when hovered), and hovers can be opened and nested
// from the keyboard.  The actions are exposed as `window.leanKeys', so
// that Emacs can call them (in an xwidget buffer, Emacs and evil own the
// keyboard), and are also bound to vim-style keys inside the page (for a
// browser window):
//
//   j / k     next / previous term          l / h   into / out of a term
//   w / b     next / previous sibling term  gg / G  first / last term
//   K, RET    show the type (hover); repeat inside it to go deeper
//   ESC, q    close the innermost hover
//   gd        go to definition (in Emacs)   y       copy the term
//   za, TAB   fold / unfold a section       P       pin these goals
//   A         all messages                  E       expected type
//   c         copy goals to a comment in the buffer
//   s         select the term for widgets    S       unselect all

const HOVERABLE = '[data-has-tooltip-on-hover]'
const CURSOR_CLASS = 'lean4-kbd-cursor'

const style = document.createElement('style')
style.textContent = `body:not([data-cursor="text"]) .${CURSOR_CLASS} {
  outline: 2px solid var(--vscode-focusBorder);
  outline-offset: 1px;
  border-radius: 2px;
}`
document.head.appendChild(style)

let current = null
const anchors = [] // the terms whose hovers we opened, innermost last

const sleep = ms => new Promise(r => setTimeout(r, ms))

// The infoview separates names and colons with non-breaking spaces; text
// leaving the page (copies, Emacs) should use ordinary ones.
const plain = text => text?.replace(/\u00a0/g, ' ')

function scope() {
    const tooltips = document.querySelectorAll('.tooltip')
    return tooltips.length ? tooltips[tooltips.length - 1] : document.querySelector('#react_root')
}

// Terms inside ROOT that belong to it (not to a hover nested inside it).
function terms(root) {
    return [...root.querySelectorAll(HOVERABLE)].filter(el => {
        const tip = el.closest('.tooltip')
        return root.classList.contains('tooltip') ? tip === root : tip === null
    })
}

// The closest enclosing term of EL inside ROOT, or null.
function enclosing(el, root) {
    const parent = el.parentElement?.closest(HOVERABLE)
    return parent && root.contains(parent) && parent !== root ? parent : null
}

function outermost(root) {
    return terms(root).filter(el => enclosing(el, root) === null)
}

function setCurrent(el) {
    if (current) current.classList.remove(CURSOR_CLASS)
    current = el ?? null
    if (current) {
        current.classList.add(CURSOR_CLASS)
        current.scrollIntoView({ block: 'nearest', inline: 'nearest' })
    }
    return plain(current?.innerText)
}

function ensure() {
    const root = scope()
    if (!current || !current.isConnected || !root.contains(current)) {
        setCurrent(outermost(root)[0])
    }
    return root
}

function step(list, delta) {
    if (!list.length) return undefined
    const i = list.indexOf(current)
    const j = i < 0 ? 0 : Math.max(0, Math.min(list.length - 1, i + delta))
    return setCurrent(list[j])
}

function fire(el, types, init = {}) {
    const rect = el.getBoundingClientRect()
    for (const type of types) {
        const Event = type.startsWith('pointer') ? PointerEvent : MouseEvent
        el.dispatchEvent(new Event(type, {
            bubbles: true, cancelable: true, view: window,
            clientX: rect.x + 2, clientY: rect.y + 2, ...init,
        }))
    }
}

const leanKeys = {
    next() {
        const root = ensure()
        return step(outermost(root), 1)
    },
    prev() {
        const root = ensure()
        return step(outermost(root), -1)
    },
    first() {
        return setCurrent(outermost(ensure())[0])
    },
    last() {
        const list = outermost(ensure())
        return setCurrent(list[list.length - 1])
    },
    child() {
        const root = ensure()
        if (!current) return undefined
        const child = terms(root).find(el => current.contains(el) && el !== current &&
            enclosing(el, root) === current)
        return child ? setCurrent(child) : plain(current.innerText)
    },
    parent() {
        const root = ensure()
        if (!current) return undefined
        const parent = enclosing(current, root)
        return parent ? setCurrent(parent) : plain(current.innerText)
    },
    nextSibling() {
        const root = ensure()
        if (!current) return undefined
        const up = enclosing(current, root)
        return step(terms(root).filter(el => enclosing(el, root) === up), 1)
    },
    prevSibling() {
        const root = ensure()
        if (!current) return undefined
        const up = enclosing(current, root)
        return step(terms(root).filter(el => enclosing(el, root) === up), -1)
    },
    // Show the type of the current term, and move into the hover.
    async hover() {
        ensure()
        if (!current) return 0
        const before = document.querySelectorAll('.tooltip').length
        const anchor = current
        fire(anchor, ['pointerover', 'pointerenter', 'mouseover', 'mouseenter', 'pointermove', 'mousemove'])
        for (let i = 0; i < 60 && document.querySelectorAll('.tooltip').length <= before; i++) await sleep(50)
        const tips = document.querySelectorAll('.tooltip')
        if (tips.length > before) {
            anchors.push(anchor)
            // The hover shows a placeholder until the server's answer arrives.
            const tip = tips[tips.length - 1]
            for (let i = 0; i < 60 && !outermost(tip).length && tip.isConnected; i++) await sleep(50)
            setCurrent(outermost(tip)[0] ?? null)
        }
        return document.querySelectorAll('.tooltip').length
    },
    // Close the innermost hover and return to the term that opened it.
    async close() {
        const anchor = anchors.pop()
        const tips = document.querySelectorAll('.tooltip')
        if (!anchor && !tips.length) return 0
        if (tips.length) fire(tips[tips.length - 1], ['pointerout', 'pointerleave', 'mouseout', 'mouseleave'], { relatedTarget: document.body })
        if (anchor) fire(anchor, ['pointerout', 'pointerleave', 'mouseout', 'mouseleave'], { relatedTarget: document.body })
        for (let i = 0; i < 40 && document.querySelectorAll('.tooltip').length >= tips.length && tips.length; i++) await sleep(50)
        // Closing one hover may close those above it; keep the stack in sync.
        while (anchors.length > document.querySelectorAll('.tooltip').length) anchors.pop()
        if (anchor?.isConnected) setCurrent(anchor)
        else setCurrent(null)
        return document.querySelectorAll('.tooltip').length
    },
    gotoDefinition() {
        ensure()
        const context = current?.dataset.vscodeContext && JSON.parse(current.dataset.vscodeContext)
        const id = context?.interactiveCodeTagId
        if (!id || !window.leanInfoviewApi) return false
        window.leanInfoviewApi.clickedContextMenu({ entry: 'goToDefinition', id })
        return true
    },
    copy() {
        ensure()
        if (!current || !window.leanEditorApi) return undefined
        const text = plain(current.innerText)
        void window.leanEditorApi.copyToClipboard(text)
        return text
    },
    toggleFold() {
        const root = ensure()
        const details = current?.closest('details') ?? root.querySelector('details')
        if (!details) return undefined
        details.open = !details.open
        return details.open
    },
    // Make EL the current term (caret.js hovers the term under its cursor).
    setCurrentTerm(el) {
        return setCurrent(el)
    },
    action(kind) {
        void window.leanInfoviewApi?.requestedAction({ kind })
        return kind
    },
    current() {
        return current?.isConnected ? plain(current.innerText) : undefined
    },
    element() {
        ensure()
        return current
    },
    depth() {
        return document.querySelectorAll('.tooltip').length
    },
    text() {
        return plain(document.body.innerText)
    },
}
window.leanKeys = leanKeys

// In-page key bindings, for a browser window; in an xwidget buffer Emacs
// reads the keys and calls `leanKeys.key' (see caret.js).
let pending = ''        // a prefix typed so far: g, z, y, yi
let count = ''
const prefixes = new Set(['g', 'z', 'y', 'yi'])
const ctrl = new Set(['d', 'u', 'f', 'b'])

document.addEventListener('keydown', e => {
    const t = e.target
    if (e.metaKey || e.altKey) return
    if (t instanceof HTMLInputElement || t instanceof HTMLTextAreaElement || t?.isContentEditable) return
    if (!leanKeys.key) return
    let key = e.key
    if (e.ctrlKey) {
        if (!ctrl.has(key)) return
        key = 'C-' + key
    }
    if (['Shift', 'Control', 'Alt', 'Meta'].includes(key)) return
    e.preventDefault()
    if (/^[0-9]$/.test(key) && !pending && (count || key !== '0')) {
        count += key
        return
    }
    const n = parseInt(count || '1', 10)
    if (key === '/' || key === '?') {
        count = ''
        const query = window.prompt(key === '/' ? 'Search forward:' : 'Search backward:')
        if (query) void leanKeys.search(query, key === '?')
        return
    }
    if (key === 'n' || key === 'N') {
        count = ''
        void leanKeys.searchAgain(key === 'N')
        return
    }
    let name = pending + key
    // y waits for a motion, unless text is selected.
    const waits = prefixes.has(name) && !(name === 'y' && (leanKeys.mode() === 'term' || leanKeys.selecting()))
    if (waits) {
        pending = name
        return
    }
    pending = ''
    count = ''
    void leanKeys.key(name, n)
}, true)
