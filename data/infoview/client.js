// Host side of the Lean infoview for Emacs (lean4-infoview.el).
//
// The infoview talks to its editor through `EditorApi' (calls from the
// page) and `InfoviewApi' (calls into the page).  Here both travel over
// plain HTTP to Emacs: page -> Emacs as POST /api, Emacs -> page as
// Server-Sent Events on /events.  Calls are matched to replies by id.

import { loadRenderInfoview } from '/dist/loader.production.min.js'

const clientId = Math.random().toString(36).slice(2) + Date.now().toString(36)
let nextId = 0
const pending = new Map()
let infoviewApi = undefined
const queued = []

function post(message) {
    return fetch('/api', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ client: clientId, ...message }),
    })
}

// For the keyboard layer: tell Emacs something, expecting no reply.
window.leanHost = { notify: (method, ...args) => post({ method, args }) }

function call(method, ...args) {
    const id = nextId++
    return new Promise((resolve, reject) => {
        pending.set(id, { resolve, reject })
        post({ id, method, args }).catch(err => {
            pending.delete(id)
            reject(err)
        })
    })
}

// The infoview's components subscribe to notifications from React
// effects, which run some time after the first render.  Events fired
// before then (in particular `serverRestarted') are missed by components
// that read the event's value at render time but only listen from their
// effect.  So we tell Emacs we are ready only once the first subscription
// arrives, i.e. once the effects of the first render have run.
let markEffectsRan
const effectsRan = new Promise(resolve => {
    markEffectsRan = resolve
})

const editorApi = {
    saveConfig: config => call('saveConfig', config),
    // The fourth argument (an AbortSignal) cannot cross the wire.
    sendClientRequest: (uri, method, params) => call('sendClientRequest', uri, method, params),
    sendClientNotification: (uri, method, params) => call('sendClientNotification', uri, method, params),
    subscribeServerNotifications: method => {
        markEffectsRan()
        return call('subscribeServerNotifications', method)
    },
    unsubscribeServerNotifications: method => call('unsubscribeServerNotifications', method),
    subscribeClientNotifications: method => {
        markEffectsRan()
        return call('subscribeClientNotifications', method)
    },
    unsubscribeClientNotifications: method => call('unsubscribeClientNotifications', method),
    copyToClipboard: text => call('copyToClipboard', text),
    insertText: (text, kind, pos) => call('insertText', text, kind, pos ?? null),
    applyEdit: edit => call('applyEdit', edit),
    showDocument: show => call('showDocument', show),
    restartFile: uri => call('restartFile', uri),
    createRpcSession: uri => call('createRpcSession', uri),
    closeRpcSession: sessionId => call('closeRpcSession', sessionId),
    readPersistentState: (container, key) => call('readPersistentState', container, key),
    savePersistentState: (container, key, value) => call('savePersistentState', container, key, value),
    deletePersistentState: (container, key) => call('deletePersistentState', container, key),
}

// Calls into the infoview run one at a time, in order, each after the
// previous one finished, as the VS Code host does (it awaits each call).
// Otherwise e.g. `serverStopped' can complete after `serverRestarted'
// and leave the infoview waiting for a server that is running.
let chain = Promise.resolve()

function invoke(method, args) {
    if (!infoviewApi) {
        queued.push([method, args])
        return
    }
    const f = infoviewApi[method]
    if (typeof f !== 'function') {
        console.error(`lean4-infoview: unknown InfoviewApi method ${method}`)
        return
    }
    chain = chain
        .then(() => f(...args))
        .catch(err => console.error(`lean4-infoview: ${method} failed`, err))
}

function handle(message) {
    if (message.type === 'reply') {
        const p = pending.get(message.id)
        if (!p) return
        pending.delete(message.id)
        if ('error' in message && message.error !== null) {
            const e = message.error
            // The infoview inspects `code' on RPC errors (e.g. to reconnect).
            p.reject(typeof e === 'object' ? e : { message: String(e) })
        } else {
            p.resolve(message.result ?? undefined)
        }
    } else if (message.type === 'call') {
        invoke(message.method, message.args ?? [])
    } else if (message.type === 'eval') {
        // Used by the keyboard layer and by tests.
        try {
            const result = (0, eval)(message.code)
            if (message.id !== undefined) post({ id: message.id, method: '__evalResult', args: [String(result)] })
        } catch (err) {
            console.error(err)
        }
    }
}

let events = undefined

function onOpen() {
    document.body.dataset.connection = 'open'
    // Reconnected (e.g. Emacs restarted the bridge): start from scratch,
    // since Emacs no longer knows this page's subscriptions and sessions.
    if (infoviewApi) {
        location.reload()
        return
    }
    const div = document.querySelector('#react_root')
    const imports = {
        '@leanprover/infoview': '/dist/index.production.min.js',
        react: '/dist/react.production.min.js',
        'react/jsx-runtime': '/dist/react-jsx-runtime.production.min.js',
        'react-dom': '/dist/react-dom.production.min.js',
    }
    loadRenderInfoview(imports, [editorApi, div], async api => {
        // Wait for the first render's effects (with a fallback, should a
        // future infoview not subscribe to anything on startup).
        await Promise.race([effectsRan, new Promise(r => setTimeout(r, 5000))])
        infoviewApi = api
        window.leanInfoviewApi = api
        window.leanEditorApi = editorApi
        for (const [method, args] of queued.splice(0)) invoke(method, args)
        post({ method: '__ready', args: [] })
    })
}

// Open the event stream from Emacs.  If it has not opened after a few
// seconds (the request was lost, e.g. on a busy machine), try again
// rather than wait forever.
function connect() {
    if (events) events.close()
    const source = new EventSource(`/events?client=${clientId}`)
    events = source
    let opened = false
    source.onmessage = e => handle(JSON.parse(e.data))
    source.onerror = () => {
        document.body.dataset.connection = 'lost'
    }
    source.addEventListener('open', () => {
        opened = true
        onOpen()
    })
    setTimeout(() => {
        if (!opened && events === source) connect()
    }, 5000)
}
connect()
