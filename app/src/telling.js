// Gedeelde kolom "Geteld" (tabblad Voorraad en Beheer > Voorraad).
// Elk ingevuld getal wordt kort na het typen in de database bewaard; elke 5 seconden worden
// de getallen opnieuw opgehaald, zodat beide schermen hetzelfde laten zien.
// Een vak waarin iemand typt (of dat nog bewaard moet worden) wordt niet overschreven.
import { $$, toast, isNet } from './lib.js';

// database-stap 9 nog niet uitgevoerd: de functie bestaat dan nog niet
const msg = e => /function|schema cache/i.test(e.message || '') ? 'De kolom Geteld werkt pas na database-stap 9 (09_telling_gedeeld.sql).' : e.message;

export function liveCounts({ container, load, save, isActive, onUpdate }) {
  let values = {};                 // stock_no -> geteld aantal (tekst)
  const timers = {}, dirty = new Set(), pending = {};
  let stopped = false, warned = false;

  function apply() {
    $$('.count-in', container).forEach(inp => {
      const no = inp.dataset.no;
      if (document.activeElement === inp || dirty.has(no)) return;
      const v = values[no] ?? '';
      if (inp.value !== v) { inp.value = v; onUpdate?.(inp); }
    });
  }
  async function refresh() {
    if (stopped || !isActive()) return;
    try {
      const rows = await load();
      const nv = {};
      for (const r of rows || []) nv[r.stock_no] = String(r.qty);
      values = nv; warned = false;
      apply();
    } catch (e) { if (!isNet(e) && !warned) { warned = true; toast(msg(e), 'error'); } }
  }
  function flush(inp) {
    const no = inp.dataset.no;
    const prev = pending[no] || Promise.resolve();
    return (pending[no] = prev.then(() => doSave(inp)));
  }
  async function doSave(inp) {
    const no = inp.dataset.no;
    clearTimeout(timers[no]);
    const v = inp.value.trim();
    if (v !== '' && !/^\d+$/.test(v)) { toast('Alleen hele getallen van 0 of meer.', 'error'); return; }
    try {
      await save(no, v === '' ? null : parseInt(v, 10));
      if (v === '') delete values[no]; else values[no] = v;
      if (inp.value.trim() === v) dirty.delete(no);       // intussen niet verder getypt
      inp.classList.remove('unsaved');
    } catch (e) {
      inp.classList.add('unsaved');
      toast(isNet(e) ? 'Geen internet: dit getal is nog niet bewaard. Probeer het zo opnieuw.' : msg(e), 'error');
    }
  }
  container.addEventListener('input', e => {
    const inp = e.target.closest('.count-in'); if (!inp) return;
    dirty.add(inp.dataset.no);
    clearTimeout(timers[inp.dataset.no]);
    timers[inp.dataset.no] = setTimeout(() => flush(inp), 800);
  });
  container.addEventListener('focusout', e => {
    const inp = e.target.closest('.count-in');
    if (inp && dirty.has(inp.dataset.no)) flush(inp);
  });
  const iv = setInterval(() => { if (!container.isConnected) { stopped = true; clearInterval(iv); } else refresh(); }, 5000);

  return {
    value: no => values[no] ?? '',
    // wacht tot alles wat getypt is ook bewaard is (vóór opslaan in de voorraad)
    async settle() {
      for (const inp of $$('.count-in', container)) if (dirty.has(inp.dataset.no)) flush(inp);
      await Promise.all(Object.values(pending));
    },
    forget(no) { clearTimeout(timers[no]); dirty.delete(no); delete values[no]; },
    reset() { values = {}; dirty.clear(); },
    refresh,
    stop() { stopped = true; clearInterval(iv); }
  };
}
