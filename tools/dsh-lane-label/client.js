// The Event lane next to the title of a session in dsh's page. dsh-plugin.mjs answers what to show.
// Written as dsh's own template for plugins without a build; without an answer nothing is shown.
window.__ModuleLoader__.load({
  id: 'drsg-kit-lane-label',
  factory(require) {
    const { createElement, useEffect, useState } = require('react')
    const style = { flex: 'none', padding: '0 6px', borderRadius: 4, fontSize: 12, lineHeight: '22px', whiteSpace: 'nowrap',
      background: 'var(--dsw-alias-fill-tsp-secondary)', color: 'var(--dsw-alias-label-tertiary)' }

    function Lane({ sessionId }) {
      const [label, setLabel] = useState(null)
      useEffect(() => {
        let gone = false
        async function look() {
          if (document.hidden) return
          let found = null
          try {
            const answer = await fetch('drsg-kit/lane?session=' + encodeURIComponent(sessionId))
            if (answer.ok) found = await answer.json()
          } catch {}
          if (!gone) setLabel(found)
        }
        setLabel(null)
        look()
        const timer = setInterval(look, 3000)
        return () => { gone = true; clearInterval(timer) }
      }, [sessionId])
      return label?.text ? createElement('span', { title: label.hint, style }, label.text) : null
    }

    const slot = 'conversation.session.header.actions'
    return { inject: ['slots'], apply(ctx) {
      ctx.slots.inject(slot, () => ctx.slots.register({ name: slot, id: 'drsg-kit-lane', order: -5 }, Lane))
    } }
  },
})
