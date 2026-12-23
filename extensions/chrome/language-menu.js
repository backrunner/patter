// The language menu. A <select> stays the source of truth and this draws it, because Chrome
// can't style the native list or search it.
const icon = '<svg viewBox="0 0 16 16" aria-hidden="true"><path d="m3.5 8.5 3 3 6-7"/></svg>';
const plain = text => text.normalize("NFD").replace(/\p{M}/gu,"").toLowerCase();

/** `names(option)` gives other names a language can be found by; the first is shown beside it. */
export function languageMenu({select,button,panel,search,list,empty,names}) {
  const label = button.querySelector("span");
  let active = null;
  const rows = () => [...list.children].filter(row=>!row.hidden);
  function mark(row) {
    active?.classList.remove("active"); active = row || null;
    active?.classList.add("active"); active?.scrollIntoView({block:"nearest"});
    if (active) search.setAttribute("aria-activedescendant",active.id); else search.removeAttribute("aria-activedescendant");
  }
  function filter() {
    const wanted = plain(search.value.trim());
    for (const row of list.children) row.hidden = !row.dataset.names.includes(wanted);
    empty.hidden = !!rows().length;
    mark(rows()[0]);
  }
  function open() {
    list.replaceChildren(...[...select.options].map((option,index)=>{
      const row = document.createElement("li"), title = document.createElement("span"), other = document.createElement("small"), known = names(option);
      row.id = "language-" + index; row.role = "option"; row.dataset.value = option.value;
      row.ariaSelected = String(option.selected);
      row.dataset.names = plain([option.text,...known].join("\n"));
      title.textContent = option.text; title.lang = option.lang; title.dir = "auto";
      other.textContent = plain(known[0] || "") === plain(option.text) ? "" : known[0];
      row.innerHTML = icon; row.append(title,other);
      return row;
    }));
    search.value = ""; empty.hidden = true;
    // Below the button, wherever a warning above it has moved it.
    document.body.style.setProperty("--menu-top",Math.round(button.getBoundingClientRect().bottom + scrollY + 6) + "px");
    document.body.classList.add("choosing"); panel.hidden = false; button.ariaExpanded = "true";
    search.focus();
    mark([...list.children].find(row=>row.ariaSelected === "true") || list.firstChild);
    active?.scrollIntoView({block:"center"});
  }
  function close(refocus = true) {
    if (panel.hidden) return;
    panel.hidden = true; button.ariaExpanded = "false"; document.body.classList.remove("choosing"); mark(null);
    if (refocus) button.focus();
  }
  function choose(row) {
    if (!row) return;
    const changed = select.value !== row.dataset.value;
    select.value = row.dataset.value; close(); sync();
    if (changed) select.dispatchEvent(new Event("change"));
  }
  function sync() {
    label.textContent = select.selectedOptions[0]?.text || ""; label.lang = select.selectedOptions[0]?.lang || "";
    button.disabled = select.disabled;
    // A change that is still being saved keeps the menu shut.
    if (select.disabled) close(false);
  }
  button.addEventListener("click",()=>panel.hidden ? open() : close());
  button.addEventListener("keydown",event=>{ if (/^Arrow(Up|Down)$/.test(event.key) && panel.hidden) { event.preventDefault(); open(); } });
  search.addEventListener("input",filter);
  panel.addEventListener("keydown",event=>{
    if (event.isComposing) return;
    const shown = rows(), at = shown.indexOf(active);
    const next = {ArrowDown:at + 1,ArrowUp:at - 1,PageDown:Math.min(at + 7,shown.length - 1),PageUp:Math.max(at - 7,0)}[event.key];
    if (next !== undefined) mark(shown[(next + shown.length) % shown.length]);
    else if (event.key === "Enter") choose(active);
    else if (event.key === "Escape") close();
    else if (event.key === "Tab") { close(); return; }
    else return;
    event.preventDefault(); event.stopPropagation();
  });
  list.addEventListener("pointermove",event=>{ const row = event.target.closest("li"); if (row && row !== active) mark(row); });
  list.addEventListener("click",event=>choose(event.target.closest("li")));
  document.addEventListener("pointerdown",event=>{ if (!panel.contains(event.target) && !button.contains(event.target)) close(false); });
  return {sync};
}
