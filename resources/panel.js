// Shows the current document with Swagger UI. The plugin calls renderSpec().
(function () {
  'use strict';

  const MAX_OPEN_DOCS = 5;
  const MAX_ISSUES = 100;

  const msg = document.getElementById('msg');
  const docsEl = document.getElementById('docs');
  const issuesEl = document.getElementById('issues');

  // One Swagger UI per open document, most recently used last, so switching
  // tabs keeps each one's expanded endpoints, inputs and authorization apart.
  const docs = new Map();
  let current = null;

  const darkQuery = window.matchMedia('(prefers-color-scheme: dark)');
  const applyTheme = () => document.documentElement.classList.toggle('dark-mode', darkQuery.matches);
  darkQuery.addEventListener('change', applyTheme);
  applyTheme();

  function jump(line) {
    if (current) window.PanelBridge.post({ type: 'jump', line, doc: current });
  }

  function showIssues(issues, title, isError) {
    const wasOpen = issuesEl.querySelector('details') ? issuesEl.querySelector('details').open : false;
    issuesEl.replaceChildren();
    issuesEl.hidden = !issues.length;
    issuesEl.className = isError ? 'error' : '';
    if (!issues.length) return;

    const details = document.createElement('details');
    details.open = isError || wasOpen;
    const summary = document.createElement('summary');
    summary.textContent = title;
    const list = document.createElement('ul');
    for (const issue of issues.slice(0, MAX_ISSUES)) {
      const button = document.createElement('button');
      button.title = 'Go to this line in the editor';
      const line = document.createElement('span');
      line.className = 'line';
      line.textContent = `Line ${issue.line}`;
      const text = document.createElement('span');
      text.textContent = issue.message;
      button.append(line, text);
      button.addEventListener('click', () => jump(issue.line));
      const item = document.createElement('li');
      item.append(button);
      list.append(item);
    }
    if (issues.length > MAX_ISSUES) {
      const more = document.createElement('li');
      more.className = 'more';
      more.textContent = `and ${issues.length - MAX_ISSUES} more`;
      list.append(more);
    }
    details.append(summary, list);
    issuesEl.append(details);
  }

  // Shows the given document's Swagger UI, or the message if there is none.
  function select(id, message) {
    const previous = docs.get(current);
    if (previous && current !== id) previous.scroll = window.scrollY;
    const changed = current !== id;
    if (changed) {
      holdId++;
      docsEl.style.minHeight = '';
    }
    current = id;
    const doc = docs.get(id);
    for (const [key, d] of docs) d.el.hidden = key !== id;
    msg.hidden = !!doc;
    if (!doc) msg.textContent = message || '';
    else if (changed) window.scrollTo(0, doc.scroll);
  }

  function drop(id) {
    const doc = docs.get(id);
    if (!doc) return;
    doc.el.remove();
    docs.delete(id);
  }

  // Adds a button to each endpoint that goes to it in the editor. The line is
  // looked up on click because editing moves it.
  function jumpPlugin(doc) {
    return () => ({
      wrapComponents: {
        OperationSummary: (Original, system) => props => {
          const h = system.React.createElement;
          const op = props.operationProps;
          const path = op.get('path');
          const method = op.get('method');
          return h('div', { className: 'jump-row' },
            h(Original, props),
            h('button', {
              className: 'jump',
              title: 'Go to this endpoint in the editor',
              'aria-label': `Go to ${method.toUpperCase()} ${path} in the editor`,
              onClick: () => jump(doc.lineOf(['paths', path, method]))
            }, 'Source'));
        },
        // Would show the stand-in address used for local files.
        InfoUrl: () => () => null
      }
    });
  }

  function mount(id, spec, lineOf, url) {
    const el = document.createElement('div');
    docsEl.append(el);
    const doc = { el, lineOf, url, json: JSON.stringify(spec), scroll: 0 };
    docs.set(id, doc);
    doc.ui = window.SwaggerUIBundle({
      domNode: el,
      deepLinking: false,
      validatorUrl: null,
      plugins: [jumpPlugin(doc)]
    });
    doc.ui.specActions.updateUrl(url);
    doc.ui.specActions.updateSpec(doc.json);
    while (docs.size > MAX_OPEN_DOCS) drop(docs.keys().next().value);
  }

  // Swagger UI empties open endpoints while it re-reads the spec. Keeping the
  // page at its height meanwhile stops the browser from moving the scroll.
  let holdId = 0;
  function holdHeight(doc) {
    const id = ++holdId;
    const start = performance.now();
    docsEl.style.minHeight = `${docsEl.offsetHeight}px`;
    let quietSince = start;
    (function wait() {
      if (id !== holdId) return;
      const now = performance.now();
      if (doc.el.querySelector('[class*="rolling-load"]')) quietSince = now;
      if (now - quietSince > 300 || now - start > 10000) docsEl.style.minHeight = '';
      else setTimeout(wait, 50);
    })();
  }

  function update(id, doc, spec, lineOf, url) {
    docs.delete(id);
    docs.set(id, doc);
    doc.lineOf = lineOf;
    const json = JSON.stringify(spec);
    if (json === doc.json && url === doc.url) return;
    holdHeight(doc);
    if (url !== doc.url) doc.ui.specActions.updateUrl(url);
    doc.ui.specActions.updateSpec(json);
    doc.json = json;
    doc.url = url;
  }

  // doc:   identifies the document across calls
  // path:  file on disk, or '' if it was never saved
  // epoch: changes when files that the spec refers to may have changed
  // fresh: rebuild from scratch (the Refresh command)
  window.renderSpec = function ({ text, doc: id, path, epoch, fresh }) {
    if (fresh) drop(id);
    const result = window.SpecTools.parse(text);

    if (result.error) {
      // Keep showing the last version that worked while the user types.
      select(id, 'This file could not be read as YAML or JSON.');
      showIssues([result.error], docs.has(id) ? 'Syntax error: showing the last valid version' : 'Syntax error', true);
      return;
    }
    if (!window.SpecTools.isSpec(result.spec)) {
      drop(id);
      select(id, 'This file is not a Swagger / OpenAPI spec (no "openapi" or "swagger" field).');
      showIssues([]);
      return;
    }

    const url = window.PanelBridge.localUrl(path || '/untitled.yaml', epoch);
    try {
      const doc = docs.get(id);
      if (doc) update(id, doc, result.spec, result.lineOf, url);
      else mount(id, result.spec, result.lineOf, url);
    } catch (e) {
      drop(id);
      select(id, `This spec could not be displayed: ${e.message}`);
      showIssues([]);
      return;
    }
    select(id);
    const issues = window.SpecTools.validate(result.spec, result.lineOf);
    showIssues(issues, issues.length === 1 ? '1 problem in this spec' : `${issues.length} problems in this spec`);
  };

  // Forgets documents that are no longer open, with any authorization entered.
  window.keepDocs = function (open) {
    for (const id of [...docs.keys()]) if (!open.includes(id)) drop(id);
  };
})();
