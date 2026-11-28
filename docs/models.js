const byId = id => document.getElementById(id);
const query = byId('query');
const table = byId('models');
const count = byId('count');
const toggle = byId('toggle');
const normalize = text => text.toLowerCase().replace(/[-‐‑‒–—−]/g, '');
const rows = Array.from(table.tBodies[0].rows, row => ({
  row,
  search: normalize(row.cells[0].textContent + ' ' + row.cells[1].textContent)
}));
const labels = {
  intro: 'Find your Keenetic or Netcraze model by its label code. Check USB installation support and choose the listed archive when preparing the drive. Linked codes open the manufacturer’s documentation.',
  'project-link': 'Back to the README',
  'search-label': 'Model or code from the label',
  'model-label': 'Model',
  'code-label': 'Code',
  'result-label': 'Entware archive',
  'usb-label': 'Entware via USB',
  help: 'If the model is missing or compatibility is uncertain, check USB storage and OPKG support for the exact model code.'
};
const russianLabels = Object.fromEntries(Object.keys(labels).map(id => [id, byId(id).textContent]));
const englishStatuses = {
  verified: 'Manufacturer guide',
  legacy: 'Project reference',
  check: 'Check compatibility',
  none: 'No USB'
};
const statuses = rows.map(({ row }) => ({
  cell: row.cells[3],
  ru: row.cells[3].textContent,
  en: englishStatuses[row.cells[3].dataset.status]
}));
const russianTitle = byId('title').textContent;
const russianPageTitle = document.title;
const russianProjectLink = byId('project-link').href;
const russianPlaceholder = query.placeholder;
let english = false;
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

function setLanguage(language) {
  english = language === 'en';
  document.documentElement.lang = language;
  document.title = english ? 'Router architecture · keenetic-entware' : russianPageTitle;
  byId('title').textContent = english ? 'Router architecture for Entware' : russianTitle;
  for (const [id, label] of Object.entries(english ? labels : russianLabels)) byId(id).textContent = label;
  byId('project-link').href = english
    ? 'https://github.com/lastik9/keenetic-entware/blob/main/README.en.md#architecture-cheat-sheet'
    : russianProjectLink;
  query.placeholder = english ? 'For example, Hopper DSL or NC-3611' : russianPlaceholder;
  for (const status of statuses) status.cell.textContent = status[language];
  render();
}

for (const language of ['ru', 'en']) {
  byId('switch-' + language).addEventListener('click', event => {
    if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    event.preventDefault();
    const url = new URL(window.location.href);
    if (language === 'en') url.searchParams.set('lang', 'en');
    else url.searchParams.delete('lang');
    history.replaceState(null, '', url);
    setLanguage(language);
  });
}
query.addEventListener('input', render);
toggle.addEventListener('click', () => {
  expanded = !expanded;
  render();
});
byId('controls').hidden = false;
setLanguage(new URLSearchParams(window.location.search).get('lang') === 'en' ? 'en' : 'ru');
