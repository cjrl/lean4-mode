// A text cursor for the Lean infoview (lean4-infoview.el), so that it
// reads like any other Emacs buffer: a block cursor that moves by
// character, word and line, scrolls the page along, searches, and
// selects and copies text, with Vim's keys (and Emacs's, sent from Emacs).
//
// The cursor stands on a character of the page's text.  Lines are the
// lines as laid out on screen.  K or RET shows the type of the term under
// the cursor, as in a source buffer; inside a hover the cursor moves over
// the hover's text.  RET on a link or button, such as a suggestion of
// "Try this", clicks it.  s selects the term under the cursor for widgets
// such as `conv?', as shift-click does, or the smallest term that holds
// the text selected with v; S unselects all.
//
// `leanKeys.key(NAME, COUNT)' is the single entry point, from Emacs and
// from the page's own key handler.  NAME is a Vim key ("j", "gg", "yiw",
// "C-d", ...).  It does what NAME does in the current mode: `text' (this
// cursor) or `term' (keys.js's cursor, which jumps between terms).

const leanKeys = window.leanKeys
const CARET = 'lean4-caret'
const TERM_CLASS = 'lean4-caret-term'
const HOVERABLE = '[data-has-tooltip-on-hover]'

const style = document.createElement('style')
style.textContent = `
#${CARET} {
  position: absolute; z-index: 100000; pointer-events: none;
  background: var(--lean4-cursor, var(--vscode-foreground));
  color: var(--vscode-editor-background);
  white-space: pre; overflow: hidden; text-align: center;
}
#${CARET}.blink {
  animation: lean4-caret-blink var(--lean4-blink-period) step-end var(--lean4-blink-delay)
             var(--lean4-blink-count);
}
@keyframes lean4-caret-blink { 0% { visibility: hidden } 50% { visibility: visible } }
#${CARET}.unfocused {
  background: transparent; color: transparent;
  outline: 1px solid var(--lean4-cursor, var(--vscode-foreground)); outline-offset: -1px;
}
.${TERM_CLASS} { background: var(--vscode-editor-findMatchBackground); border-radius: 2px; }
`
document.head.appendChild(style)

const caretEl = document.createElement('div')
caretEl.id = CARET
caretEl.hidden = true

let mode = document.body.dataset.cursor === 'term' ? 'term' : 'text'
// As Emacs's `blink-cursor-mode': "INTERVAL DELAY BLINKS" in seconds, or
// "off".  After BLINKS blinks (0: never) the cursor stays on.
const blink = (() => {
    const [interval, delay, blinks] = (document.body.dataset.blink ?? '0.5 0.5 10').split(' ').map(Number)
    if (!(interval > 0)) return null
    return { period: `${2 * interval}s`, delay: `${delay}s`, count: blinks > 0 ? String(blinks) : 'infinite' }
})()
let blinkFrom = null    // where the cursor was when it started blinking
if (blink) {
    document.documentElement.style.setProperty('--lean4-blink-period', blink.period)
    document.documentElement.style.setProperty('--lean4-blink-delay', blink.delay)
    document.documentElement.style.setProperty('--lean4-blink-count', blink.count)
}
// Emacs tells an xwidget page; a browser window knows itself.
let focused = document.hasFocus()
let pos = null          // {node, offset}: the character the cursor is on
let goalX = null        // the column j and k keep to, in pixels
let anchor = null       // where the selection started, a position, or null
let linewise = false    // V rather than v
let lastSearch = null   // {query, backward}
let layoutCache = null
let lastScope = null
let moved = true        // whether the cursor moved since it entered a hover
const saved = []        // where the cursor was in the scopes around the hover

const plain = text => text?.replace(/ /g, ' ')

// Like keys.js: the innermost hover, or else the infoview.
function scope() {
    const tips = document.querySelectorAll('.tooltip')
    return tips.length ? tips[tips.length - 1] : document.querySelector('#react_root')
}

// The visible characters of ROOT, in order, grouped into lines.
function layout() {
    const root = scope()
    if (layoutCache && layoutCache.root === root) return layoutCache
    const chars = []
    if (root) {
        const own = node => {
            const tip = node.parentElement?.closest('.tooltip')
            return root.classList.contains('tooltip') ? tip === root : !tip
        }
        const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, {
            acceptNode: n => (n.data.length && own(n) && !caretEl.contains(n)
                ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_REJECT),
        })
        const range = document.createRange()
        const sx = window.scrollX, sy = window.scrollY
        for (let node = walker.nextNode(); node; node = walker.nextNode()) {
            const text = node.data
            for (let i = 0; i < text.length;) {
                const len = text.codePointAt(i) > 0xffff ? 2 : 1
                range.setStart(node, i)
                range.setEnd(node, i + len)
                const rects = range.getClientRects()
                // Collapsed white space has no box, or (in WebKit) one
                // without width: not somewhere the cursor can stand.
                if (rects.length && rects[rects.length - 1].width > 0.5) {
                    const r = rects[rects.length - 1]
                    chars.push({
                        node, offset: i, len, ch: text.slice(i, i + len),
                        left: r.left + sx, right: r.right + sx, top: r.top + sy, bottom: r.bottom + sy,
                    })
                }
                i += len
            }
        }
    }
    const lines = []
    for (const c of chars) {
        const line = lines[lines.length - 1]
        const mid = (c.top + c.bottom) / 2
        // A new line when the character is below the current one, or when
        // the text starts again from further left (a new block).
        if (!line || mid > line.bottom || (c.left < line.chars[line.chars.length - 1].left - 1 && mid > line.top + 1)) {
            lines.push({ chars: [c], top: c.top, bottom: c.bottom })
        } else {
            line.chars.push(c)
            line.top = Math.min(line.top, c.top)
            line.bottom = Math.max(line.bottom, c.bottom)
        }
    }
    let n = 0
    for (const [i, line] of lines.entries()) for (const c of line.chars) { c.line = i; c.index = n++ }
    layoutCache = { root, chars, lines }
    return layoutCache
}

new MutationObserver(records => {
    if (records.some(r => !caretEl.contains(r.target))) {
        layoutCache = null
        scheduleRender()
    }
}).observe(document.documentElement, { subtree: true, childList: true, characterData: true, attributes: true, attributeFilter: ['open', 'style', 'hidden'] })
window.addEventListener('resize', () => { layoutCache = null; scheduleRender() })

// Entering a hover puts the cursor at its beginning; leaving one, back
// where it was opened from.  Everything that uses the cursor's position
// calls this first, so that a key pressed as soon as a hover opens or
// closes, before the code that opened or closed it is done, counts.
function enterScope() {
    const root = scope()
    if (root === lastScope) return
    const back = saved.findIndex(s => s.root === root)
    if (back >= 0) {
        ({ pos, lastPoint } = saved[back])
        saved.length = back
        moved = true
    } else if (root?.classList.contains('tooltip')) {
        saved.push({ root: lastScope, pos, lastPoint })
        pos = null
        lastPoint = null
        moved = false
    }
    lastScope = root
}

// The index of the character the cursor is on, finding it again after
// the page changed: same text node, else the same place on screen.
let lastPoint = null
function current() {
    enterScope()
    const { chars } = layout()
    if (!chars.length) return -1
    // The answer replaces the hover's placeholder, and may move it.
    if (!moved) pos = lastPoint = null
    if (pos) {
        const i = chars.findIndex(c => c.node === pos.node && c.offset === pos.offset)
        if (i >= 0) return i
    }
    let best = 0
    if (lastPoint) {
        let bestScore = Infinity
        for (const c of chars) {
            const score = Math.abs(c.top - lastPoint.y) * 4 + Math.abs(c.left - lastPoint.x)
            if (score < bestScore) { bestScore = score; best = c.index }
        }
    }
    const c = chars[best]
    pos = { node: c.node, offset: c.offset }
    lastPoint = { x: c.left, y: c.top }
    goalX = (c.left + c.right) / 2
    return best
}

function setIndex(i, keepGoal = false) {
    enterScope()
    moved = true
    const { chars } = layout()
    if (!chars.length) { pos = null; return render() }
    const c = chars[Math.max(0, Math.min(chars.length - 1, i))]
    pos = { node: c.node, offset: c.offset }
    lastPoint = { x: c.left, y: c.top }
    if (!keepGoal) goalX = (c.left + c.right) / 2
    return render(true)
}

let renderQueued = false
function scheduleRender() {
    if (renderQueued) return
    renderQueued = true
    requestAnimationFrame(() => { renderQueued = false; render() })
}

function termAt(c) {
    return c?.node.parentElement?.closest(HOVERABLE) ?? null
}

// Something to click at C: a link or a button, but not a term, or null.
const CLICKABLE = 'a, button, .link.pointer'
function clickableAt(c) {
    return c?.node.parentElement?.closest(CLICKABLE) ?? null
}

// Do what RET does at the cursor: click a link, or else show the type.
// In "[apply] simp only [foo]" only [apply] is a link; RET on the rest,
// which has no type to show, means it too.
function activate() {
    const i = current()
    if (i < 0) return 0
    const c = layout().chars[i]
    let link = clickableAt(c)
    if (!link && !termAt(c)) {
        const links = new Set(lineOf(i).chars.map(clickableAt).filter(Boolean))
        if (links.size === 1) [link] = links
    }
    if (!link) return openHover()
    link.click()
    return true
}

// The first and last index of the selection, or of the cursor's character.
function selectedRange(chars, i) {
    const a = anchor ? chars.findIndex(c => c.node === anchor.node && c.offset === anchor.offset) : i
    if (a < 0) return [i, i]
    let [from, to] = a <= i ? [a, i] : [i, a]
    if (anchor && linewise) {
        const { lines } = layout()
        from = lines[chars[from].line].chars[0].index
        const last = lines[chars[to].line].chars
        to = last[last.length - 1].index
    }
    return [from, to]
}

// Select EL for widgets, or unselect it.  Shift-click is the infoview's
// own way to; it reaches the nearest thing around EL that can be selected.
// Return whether that changed what is selected.
async function toggleSelected(el) {
    const selected = () => [...document.querySelectorAll('.highlight-selected')]
    const before = selected()
    el.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, view: window, shiftKey: true }))
    for (let n = 0; n < 20; n++) {
        const now = selected()
        if (now.length !== before.length || now.some((e, k) => e !== before[k])) return true
        await new Promise(r => setTimeout(r, 25))
    }
    return false
}

async function selectTerm() {
    const { chars } = layout()
    const i = current()
    if (i < 0) return false
    const [from, to] = selectedRange(chars, i)
    let el = chars[from].node.parentElement
    if (anchor) {
        // The smallest term that holds all of the selected text.  Blanks
        // at its ends belong to no term, or to a larger one.
        let a = from, b = to
        while (a < b && !plain(chars[a].ch).trim()) a++
        while (b > a && !plain(chars[b].ch).trim()) b--
        el = termAt(chars[a])
        while (el && !el.contains(chars[b].node)) el = el.parentElement?.closest(HOVERABLE) ?? null
        anchor = null
        window.getSelection().removeAllRanges()
        render()
        if (!el) return false
    } else {
        el = termAt(chars[i]) ?? el
    }
    return toggleSelected(el)
}

function unselectAll() {
    let found = false
    for (const el of document.querySelectorAll('[data-vscode-context]')) {
        const id = JSON.parse(el.dataset.vscodeContext).selectedLocationsId
        if (!id) continue
        found = true
        void window.leanInfoviewApi?.clickedContextMenu({ entry: 'unselectAll', id })
    }
    return found
}

function render(scroll = false) {
    document.querySelectorAll('.' + TERM_CLASS).forEach(e => e.classList.remove(TERM_CLASS))
    if (mode !== 'text') {
        caretEl.hidden = true
        return undefined
    }
    if (!caretEl.isConnected) document.body.appendChild(caretEl)
    const { chars } = layout()
    const i = current()
    const c = chars[i]
    if (!c) { caretEl.hidden = true; return undefined }
    const font = getComputedStyle(c.node.parentElement)
    caretEl.hidden = false
    // Blinking starts again whenever the cursor moves, as in Emacs.
    const here = `${c.index}:${c.left}:${c.top}:${focused}`
    if (!focused || !blink) {
        caretEl.className = focused ? '' : 'unfocused'
        blinkFrom = null
    } else if (here !== blinkFrom) {
        blinkFrom = here
        caretEl.className = ''
        void caretEl.offsetWidth // restart the animation
        caretEl.className = 'blink'
    }
    caretEl.textContent = c.ch === ' ' || c.ch === ' ' ? ' ' : c.ch
    Object.assign(caretEl.style, {
        left: c.left + 'px', top: c.top + 'px',
        width: Math.max(c.right - c.left, 2) + 'px', height: (c.bottom - c.top) + 'px',
        fontFamily: font.fontFamily, fontSize: font.fontSize, fontWeight: font.fontWeight,
        fontStyle: font.fontStyle, lineHeight: (c.bottom - c.top) + 'px',
    })
    termAt(c)?.classList.add(TERM_CLASS)
    if (anchor) select(chars, i)
    if (scroll) scrollTo(c)
    return plain(c.ch)
}

// Scroll as little as needed to show C, as Emacs does.
function scrollTo(c) {
    const margin = (c.bottom - c.top) * 2
    const top = c.top - window.scrollY, bottom = c.bottom - window.scrollY
    if (top < margin) window.scrollBy(0, top - margin)
    else if (bottom > window.innerHeight - margin) window.scrollBy(0, bottom - window.innerHeight + margin)
}

function select(chars, i) {
    const sel = window.getSelection()
    const a = chars.findIndex(c => c.node === anchor.node && c.offset === anchor.offset)
    if (a < 0) { anchor = null; sel.removeAllRanges(); return }
    const [from, to] = selectedRange(chars, i)
    sel.setBaseAndExtent(chars[from].node, chars[from].offset, chars[to].node, chars[to].offset + chars[to].len)
}

// The text from index FROM to TO, with new lines between lines.
function textBetween(from, to) {
    const { chars } = layout()
    let out = ''
    for (let i = from; i <= to; i++) {
        if (i > from && chars[i].line !== chars[i - 1].line) out += '\n'
        else if (i > from && chars[i].left - chars[i - 1].right > 2) out += ' '
        out += chars[i].ch
    }
    return plain(out)
}

function copy(text) {
    if (text && window.leanEditorApi) void window.leanEditorApi.copyToClipboard(text)
    return text
}

// Characters of a word, of punctuation, and white space.
const kind = ch => (/[\p{L}\p{N}_'!?₀-₉]/u.test(ch) ? 2 : /\s| /.test(ch) ? 0 : 1)

function lineOf(i) {
    const { chars, lines } = layout()
    return lines[chars[i].line]
}

// Motions: functions from the current index and a count to a new index.
function wordForward(i, n, end) {
    const { chars } = layout()
    const last = chars.length - 1
    const same = (j, k) => kind(chars[j].ch) === k && chars[j].line === chars[j - 1].line
    for (; n > 0 && i < last; n--) {
        let j = i
        if (end) {
            j++
            while (j < last && kind(chars[j].ch) === 0) j++
            const k = kind(chars[j].ch)
            while (j < last && same(j + 1, k)) j++
        } else {
            const k = kind(chars[j].ch)
            if (k !== 0) while (j < last && same(j + 1, k)) j++
            j++
            while (j < last && kind(chars[j].ch) === 0) j++
        }
        i = Math.min(j, last)
    }
    return i
}

function wordBackward(i, n) {
    const { chars } = layout()
    for (; n > 0; n--) {
        let j = i - 1
        while (j > 0 && kind(chars[j].ch) === 0) j--
        const w = kind(chars[Math.max(j, 0)].ch)
        while (j > 0 && kind(chars[j - 1].ch) === w && chars[j - 1].line === chars[j].line) j--
        i = Math.max(j, 0)
    }
    return i
}

function vertical(i, n) {
    const { lines } = layout()
    const line = Math.max(0, Math.min(lines.length - 1, layout().chars[i].line + n))
    let best = lines[line].chars[0]
    for (const c of lines[line].chars) {
        if (Math.abs((c.left + c.right) / 2 - goalX) < Math.abs((best.left + best.right) / 2 - goalX)) best = c
    }
    return best.index
}

function screenLine(fraction) {
    const { lines } = layout()
    const y = window.scrollY + window.innerHeight * fraction
    let best = lines[0]
    for (const l of lines) if (Math.abs((l.top + l.bottom) / 2 - y) < Math.abs((best.top + best.bottom) / 2 - y)) best = l
    return best.chars[0].index
}

function linesOnScreen(fraction) {
    const { lines } = layout()
    const h = lines.length ? (lines[0].bottom - lines[0].top) || 16 : 16
    return Math.max(1, Math.floor(window.innerHeight * fraction / h))
}

function search(query, backward, from) {
    const { chars } = layout()
    if (!query || !chars.length) return from
    const text = chars.map(c => c.ch).join('')
    const fold = query === query.toLowerCase()
    const hay = fold ? plain(text).toLowerCase() : plain(text)
    const needle = fold ? query.toLowerCase() : query
    // Indexes into TEXT are in code units; characters may be two.
    const unitOf = []
    let u = 0
    for (const c of chars) { unitOf.push(u); u += c.len }
    const at = unit => unitOf.findIndex((x, j) => x <= unit && (j + 1 === unitOf.length || unitOf[j + 1] > unit))
    let found
    if (backward) {
        found = hay.lastIndexOf(needle, unitOf[from] - 1)
        if (found < 0) found = hay.lastIndexOf(needle)
    } else {
        found = hay.indexOf(needle, unitOf[from] + 1)
        if (found < 0) found = hay.indexOf(needle)
    }
    return found < 0 ? undefined : at(found)
}

// The motions, by key.
const motions = {
    h: (i, n) => Math.max(i - n, lineOf(i).chars[0].index),
    l: (i, n) => { const l = lineOf(i).chars; return Math.min(i + n, l[l.length - 1].index) },
    j: (i, n) => vertical(i, n),
    k: (i, n) => vertical(i, -n),
    w: (i, n) => wordForward(i, n, false),
    e: (i, n) => wordForward(i, n, true),
    b: (i, n) => wordBackward(i, n),
    0: i => lineOf(i).chars[0].index,
    '^': i => (lineOf(i).chars.find(c => kind(c.ch) !== 0) ?? lineOf(i).chars[0]).index,
    $: i => { const l = lineOf(i).chars; return l[l.length - 1].index },
    gg: () => 0,
    G: () => layout().chars.length - 1,
    H: () => screenLine(0.1),
    M: () => screenLine(0.5),
    L: () => screenLine(0.9),
    'C-d': (i, n) => vertical(i, linesOnScreen(0.5) * n),
    'C-u': (i, n) => vertical(i, -linesOnScreen(0.5) * n),
    'C-f': (i, n) => vertical(i, linesOnScreen(0.9) * n),
    'C-b': (i, n) => vertical(i, -linesOnScreen(0.9) * n),
}
const keepsGoal = new Set(['j', 'k', 'C-d', 'C-u', 'C-f', 'C-b'])

function move(name, n) {
    const i = current()
    if (i < 0) return undefined
    const j = motions[name](i, n)
    if (j === undefined) return undefined
    return setIndex(j, keepsGoal.has(name))
}

// The range a yank with motion NAME covers, from index I.
function yankRange(name, i, n) {
    const { chars } = layout()
    if (name === 'yy' || name === 'Y') {
        const last = lines => lines[lines.length - 1]
        const from = lineOf(i).chars[0].index
        const toLine = layout().lines[Math.min(layout().lines.length - 1, chars[i].line + n - 1)]
        return [from, last(toLine.chars).index]
    }
    if (name === 'yiw') {
        const w = kind(chars[i].ch)
        let a = i, b = i
        while (a > 0 && kind(chars[a - 1].ch) === w && chars[a - 1].line === chars[i].line) a--
        while (b + 1 < chars.length && kind(chars[b + 1].ch) === w && chars[b + 1].line === chars[i].line) b++
        return [a, b]
    }
    if (name === 'yt') {
        const term = termAt(chars[i])
        return term ? term : undefined
    }
    const motion = name.slice(1)
    if (!motions[motion]) return undefined
    const j = motions[motion](i, n)
    if (j < i) return [j, i - 1]
    if (motion === 'w') {
        // Like Vim: up to the next word, or the end of the line.
        const end = lineOf(i).chars[lineOf(i).chars.length - 1].index
        return [i, j > i && chars[j].line === chars[i].line && j !== chars.length - 1 ? j - 1 : Math.min(j, end)]
    }
    return [i, j]
}

const textKeys = {
    v() { if (anchor && !linewise) return this.Escape(); anchor = { ...pos }; linewise = false; return render() },
    V() { if (anchor && linewise) return this.Escape(); anchor = { ...pos }; linewise = true; return render() },
    Escape() {
        if (anchor) {
            anchor = null
            window.getSelection().removeAllRanges()
            return render()
        }
        return closeHover()
    },
    q() { return this.Escape() },
    y() {
        if (!anchor) return undefined
        const sel = plain(window.getSelection().toString())
        anchor = null
        window.getSelection().removeAllRanges()
        render()
        return copy(sel)
    },
    K: () => openHover(),
    Enter: () => activate(),
    s: () => selectTerm(),
    S: () => unselectAll(),
    gd() {
        const { chars } = layout()
        const i = current()
        const term = termAt(chars[i])
        if (term) {
            leanKeys.setCurrentTerm(term)
            return leanKeys.gotoDefinition()
        }
        // A hypothesis's name has no definition: Emacs finds where the
        // proof introduced it.
        const hyp = chars[i]?.node.parentElement?.closest('.goal-hyp')
        const inHyp = j => chars[j] && hyp.contains(chars[j].node) && kind(chars[j].ch) !== 0
        if (!hyp || !inHyp(i)) return false
        let a = i, b = i
        while (inHyp(a - 1)) a--
        while (inHyp(b + 1)) b++
        const name = chars.slice(a, b + 1).map(c => c.ch).join('')
        window.leanHost?.notify('__gotoName', name)
        return name
    },
    Tab() {
        const c = layout().chars[current()]
        const details = c?.node.parentElement?.closest('details') ?? scope()?.querySelector('details')
        if (!details) return undefined
        details.open = !details.open
        return details.open
    },
    zz() { scrollCenter(0.5); return true },
    zt() { scrollCenter(0); return true },
    zb() { scrollCenter(1); return true },
}
textKeys.za = textKeys.Tab

function scrollCenter(fraction) {
    const c = layout().chars[current()]
    if (!c) return
    const h = c.bottom - c.top
    window.scrollTo(window.scrollX, c.top - (window.innerHeight - h) * fraction)
}

async function openHover() {
    const c = layout().chars[current()]
    const term = termAt(c)
    if (!term) return 0
    leanKeys.setCurrentTerm(term)
    const depth = await leanKeys.hover()
    layoutCache = null
    render(true)
    return depth
}

async function closeHover() {
    const depth = await leanKeys.close()
    layoutCache = null
    render(true)
    return depth
}

// In term mode, the old keys of keys.js.
const termKeys = {
    j: () => leanKeys.next(), k: () => leanKeys.prev(),
    l: () => leanKeys.child(), h: () => leanKeys.parent(),
    w: () => leanKeys.nextSibling(), b: () => leanKeys.prevSibling(),
    gg: () => leanKeys.first(), G: () => leanKeys.last(),
    K: () => leanKeys.hover(), Enter: () => leanKeys.hover(),
    Escape: () => leanKeys.close(), q: () => leanKeys.close(),
    gd: () => leanKeys.gotoDefinition(), y: () => leanKeys.copy(),
    s: () => leanKeys.select(), S: () => unselectAll(),
    Tab: () => leanKeys.toggleFold(), za: () => leanKeys.toggleFold(),
}
const actions = {
    P: () => leanKeys.action('togglePin'), A: () => leanKeys.action('toggleAllMessages'),
    E: () => leanKeys.action('toggleExpectedType'), c: () => leanKeys.action('copyToComment'),
}

leanKeys.key = (name, count = 1) => {
    const n = Math.max(1, count | 0)
    if (actions[name]) return actions[name]()
    if (mode === 'term') {
        const f = termKeys[name]
        if (!f) return undefined
        let r
        for (let i = 0; i < (/^[jkwb]$/.test(name) ? n : 1); i++) r = f()
        return r
    }
    if (name.startsWith('y') && name.length > 1) {
        const range = yankRange(name, current(), n)
        if (range instanceof Element) return copy(plain(range.innerText))
        return range ? copy(textBetween(range[0], range[1])) : undefined
    }
    if (motions[name]) return move(name, n)
    if (textKeys[name]) return textKeys[name]()
    return undefined
}

// Select the current term of term mode for widgets, or unselect it.
leanKeys.select = () => {
    const el = leanKeys.element()
    return el ? toggleSelected(el) : false
}

leanKeys.search = (query, backward = false) => {
    if (mode !== 'text') return undefined
    lastSearch = { query, backward }
    const j = search(query, backward, current())
    return j === undefined ? false : (setIndex(j), true)
}
leanKeys.searchAgain = (reverse = false) => {
    if (!lastSearch) return false
    const j = search(lastSearch.query, lastSearch.backward !== reverse, current())
    return j === undefined ? false : (setIndex(j), true)
}
leanKeys.setMode = m => {
    mode = m === 'term' ? 'term' : 'text'
    document.body.dataset.cursor = mode
    if (mode === 'text') leanKeys.setCurrentTerm(null)
    anchor = null
    window.getSelection().removeAllRanges()
    render(true)
    return mode
}
leanKeys.mode = () => mode
leanKeys.setFocused = f => { focused = !!f; render(); return focused }
leanKeys.selecting = () => !!anchor
// The cursor's character, line (from 1) and column (from 0), for tests.
leanKeys.caret = () => {
    const { chars } = layout()
    const i = current()
    if (i < 0) return null
    const c = chars[i]
    return { ch: plain(c.ch), line: c.line + 1, column: i - lineOf(i).chars[0].index,
             lineText: textBetween(lineOf(i).chars[0].index, lineOf(i).chars[lineOf(i).chars.length - 1].index),
             term: plain(termAt(c)?.innerText) }
}
leanKeys.caretTo = text => {
    const { chars } = layout()
    const all = chars.map(c => c.ch).join('')
    const unit = plain(all).indexOf(text)
    if (unit < 0) return false
    let u = 0
    for (const c of chars) { if (u >= unit) return (setIndex(c.index), true); u += c.len }
    return false
}

// The character nearest the point X, Y of the page, or undefined.  Past
// the end of a line that is its last character, as in a buffer.
function nearest(x, y) {
    const { lines } = layout()
    let line, best = Infinity
    for (const l of lines) {
        const d = y < l.top ? l.top - y : y > l.bottom ? y - l.bottom : 0
        if (d < best) { best = d; line = l }
    }
    if (!line) return undefined
    let c = line.chars[0]
    for (const d of line.chars) {
        const dx = x < d.left ? d.left - x : x > d.right ? x - d.right : 0
        const cx = x < c.left ? c.left - x : x > c.right ? x - c.right : 0
        if (dx < cx) c = d
    }
    return c
}

// A click puts the cursor where it is, as in a buffer.
document.addEventListener('mouseup', e => {
    if (mode !== 'text' || e.button !== 0 || !window.getSelection().isCollapsed) return
    const c = nearest(e.clientX + window.scrollX, e.clientY + window.scrollY)
    if (c) setIndex(c.index)
}, true)

window.addEventListener('focus', () => leanKeys.setFocused(true))
window.addEventListener('blur', () => { if (!document.body.dataset.emacsFocus) leanKeys.setFocused(false) })

render()
