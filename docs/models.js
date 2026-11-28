const byId = id => document.getElementById(id);
const query = byId('query');
const table = byId('models');
const count = byId('count');
const toggle = byId('toggle');
const english = new URLSearchParams(window.location.search).get('lang') === 'en';
const normalize = text => text.toLowerCase().replace(/[-‐‑‒–—−]/g, '');
const rows = Array.from(table.tBodies[0].rows, row => ({
  row,
  search: normalize(row.cells[0].textContent + ' ' + row.cells[1].textContent)
}));

if (english) {
  document.documentElement.lang = 'en';
  document.title = 'Router architecture · keenetic-entware';
  const labels = {
    title: 'Router architecture for Entware',
    intro: 'Find your Keenetic or Netcraze model by the code on its label. Select the value in the last column when preparing the drive.',
    'project-link': 'Back to the README',
    'search-label': 'Model or code from the label',
    'model-label': 'Model',
    'code-label': 'Code',
    'result-label': 'Select in the setup menu',
    help: 'If the model is missing or marked “Check compatibility”, verify the exact code in the manufacturer’s documentation before preparing the drive.'
  };
  for (const [id, label] of Object.entries(labels)) byId(id).textContent = label;
  byId('project-link').href = 'https://github.com/lastik9/keenetic-entware/blob/main/README.en.md#architecture-cheat-sheet';
  query.placeholder = 'For example, Hopper DSL or NC-3611';
  for (const { row } of rows) {
    const result = row.cells[2];
    if (result.dataset.result === 'none') result.textContent = 'No USB';
    if (result.dataset.result === 'unknown') result.textContent = 'Check compatibility';
  }
}

let expanded = false;

function render() {
  const terms = normalize(query.value).trim().split(/\s+/).filter(Boolean);
  const searching = terms.length > 0;
  let matches = 0;

  rows.forEach(({ row, search }, index) => {
    const match = terms.every(term => search.includes(term));
    if (match) matches++;
    row.hidden = searching ? !match : !expanded && index >= 5;
  });

  table.hidden = matches === 0;
  count.hidden = !searching;
  count.textContent = matches
    ? (english ? 'Matches: ' : 'Найдено: ') + matches
    : english ? 'Model not found' : 'Модель не найдена';
  toggle.hidden = searching;
  toggle.setAttribute('aria-expanded', String(expanded));
  toggle.textContent = english
    ? (expanded ? 'Collapse list' : 'Show all models')
    : (expanded ? 'Свернуть список' : 'Показать все модели');
}

query.addEventListener('input', render);
toggle.addEventListener('click', () => {
  expanded = !expanded;
  render();
});
byId('controls').hidden = false;
render();
