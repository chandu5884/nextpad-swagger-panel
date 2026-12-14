// Parsing, source lines and validation for Swagger / OpenAPI documents.
// No DOM access, so tests/spec-tools.test.js can run it under Node.
(function (root, factory) {
  if (typeof module === 'object' && module.exports) module.exports = factory(require('./js-yaml.min.js'));
  else root.SpecTools = factory(root.jsyaml);
})(this, function (jsyaml) {
  'use strict';

  const isObj = v => v !== null && typeof v === 'object' && !Array.isArray(v);
  const has = (o, k) => Object.prototype.hasOwnProperty.call(o, k);

  // JSON-compatible types plus "<<". The default schema would turn an unquoted
  // date in an example into a Date object, which Swagger UI can't display.
  const SCHEMA = jsyaml.JSON_SCHEMA.extend({ implicit: [jsyaml.types.merge] });

  // Returns { spec, lineOf } or { error: { message, line } }. Lines are 1-based.
  function parse(text) {
    let top = { line: 0, children: [] };
    const stack = [top];
    let spec;
    try {
      spec = jsyaml.load(text, {
        schema: SCHEMA,
        listener(event, state) {
          if (event === 'open') {
            const node = { line: state.line, children: [], value: undefined };
            stack[stack.length - 1].children.push(node);
            stack.push(node);
          } else {
            stack.pop().value = state.result;
          }
        }
      });
    } catch (e) {
      return { error: { message: e.reason || e.message, line: e.mark ? e.mark.line + 1 : 1 } };
    }
    top = top.children[top.children.length - 1] || top;
    return { spec, lineOf: path => lineOf(top, path) };
  }

  // js-yaml first reads a value as a possible mapping key, so a flow
  // collection can be wrapped in a node that holds the same value.
  function unwrap(node) {
    while (node.children.length === 1 && isSameCollection(node, node.children[0])) node = node.children[0];
    return node;
  }

  function isSameCollection(a, b) {
    return a.value !== null && typeof a.value === 'object' && a.value === b.value;
  }

  function childNode(node, key) {
    node = unwrap(node);
    if (Array.isArray(node.value)) {
      const item = node.children[key];
      return item && { line: item.line, node: item };
    }
    if (!isObj(node.value)) return undefined;
    if (!node.index) {
      node.index = new Map();
      for (let i = 0; i + 1 < node.children.length; i += 2) {
        node.index.set(String(node.children[i].value), { line: node.children[i].line, node: node.children[i + 1] });
      }
    }
    return node.index.get(String(key));
  }

  // Line of the deepest part of the path that is written in this document.
  function lineOf(rootNode, path) {
    let node = rootNode;
    let line = rootNode.line;
    for (const key of path) {
      const child = childNode(node, key);
      if (!child) break;
      line = child.line;
      node = child.node;
    }
    return line + 1;
  }

  function isSpec(spec) {
    return isObj(spec) && (has(spec, 'openapi') || has(spec, 'swagger'));
  }

  function resolvePointer(spec, ref) {
    let node = spec;
    let parts;
    try {
      parts = decodeURIComponent(ref.slice(1)).split('/').slice(1);
    } catch (e) {
      return undefined;
    }
    for (const part of parts) {
      const key = part.replace(/~1/g, '/').replace(/~0/g, '~');
      // A pointer may pass through another $ref; that can't be judged here.
      if (isObj(node) && !has(node, key) && typeof node.$ref === 'string') return node;
      if (node === null || typeof node !== 'object' || !has(node, key)) return undefined;
      node = node[key];
    }
    return node;
  }

  const METHODS = ['get', 'put', 'post', 'delete', 'options', 'head', 'patch', 'trace', 'query'];
  // Keys that hold free-form data, where "$ref" is not a reference.
  const DATA_KEYS = new Set(['example', 'examples', 'default', 'enum', 'const', 'value']);
  // Keys whose children are named by the author, so "default" is just a name.
  const NAME_MAPS = new Set(['properties', 'patternProperties', 'responses', 'schemas', 'definitions', '$defs',
    'parameters', 'requestBodies', 'headers', 'paths', 'callbacks', 'links', 'pathItems', 'webhooks',
    'securitySchemes', 'securityDefinitions', 'dependentSchemas', 'content', 'encoding', 'variables']);

  // Common mistakes that Swagger UI shows badly or not at all. This is not a
  // full schema validation. Returns [{ line, message }] sorted by line.
  function validate(spec, lineOf) {
    const issues = [];
    const add = (path, message) => issues.push({ line: lineOf(path), message });
    const isV2 = has(spec, 'swagger');
    const version = String(isV2 ? spec.swagger : spec.openapi);
    const key = isV2 ? 'swagger' : 'openapi';
    const minor = isV2 ? 0 : Number((/^3\.(\d+)/.exec(version) || [])[1]);

    if (typeof spec[key] !== 'string') {
      add([key], `"${key}" must be text in quotes, for example "${isV2 ? '2.0' : '3.0.3'}"`);
    } else if (isV2 ? version !== '2.0' : !/^3\.[012](\.\d+)?(-.+)?$/.test(version)) {
      add([key], `Unsupported ${key} version "${version}"`);
    }

    if (!isObj(spec.info)) {
      add(['info'], 'Missing "info" section');
    } else {
      for (const field of ['title', 'version']) {
        if (spec.info[field] === undefined || spec.info[field] === null) add(['info'], `"info" is missing "${field}"`);
        else if (typeof spec.info[field] !== 'string') add(['info', field], `info.${field} must be text: put it in quotes`);
      }
    }

    if (spec.paths === undefined || spec.paths === null) {
      if (isV2 || !(minor >= 1)) add(['paths'], 'Missing "paths" section');
      else if (!spec.components && !spec.webhooks) add([], 'Needs at least one of "paths", "components" or "webhooks"');
    } else if (!isObj(spec.paths)) {
      add(['paths'], '"paths" must be a set of paths');
    }

    const schemes = (isV2 ? spec.securityDefinitions : isObj(spec.components) && spec.components.securitySchemes) || {};
    const checkSecurity = (security, path) => {
      if (!Array.isArray(security)) return;
      security.forEach((entry, i) => {
        if (!isObj(entry)) return;
        for (const name of Object.keys(entry)) {
          if (!has(schemes, name)) add([...path, i, name], `Security scheme "${name}" is not defined`);
        }
      });
    };
    checkSecurity(spec.security, ['security']);

    const operationIds = new Map();
    const paths = isObj(spec.paths) ? spec.paths : {};
    for (const p of Object.keys(paths)) {
      if (p.startsWith('x-')) continue;
      const item = paths[p];
      const itemPath = ['paths', p];
      if (!p.startsWith('/')) add(itemPath, `Path "${p}" must start with "/"`);
      if (!isObj(item)) continue;
      const shared = checkParameters(item.parameters, [...itemPath, 'parameters']);

      for (const method of METHODS) {
        const op = item[method];
        if (op === undefined) continue;
        const opPath = [...itemPath, method];
        const label = `${method.toUpperCase()} ${p}`;
        if (!isObj(op)) {
          add(opPath, `${label} has no content`);
          continue;
        }

        if (typeof op.operationId === 'string') {
          if (operationIds.has(op.operationId)) {
            add([...opPath, 'operationId'], `operationId "${op.operationId}" is already used by ${operationIds.get(op.operationId)}`);
          } else {
            operationIds.set(op.operationId, label);
          }
        }

        checkResponses(op, opPath, label);
        checkSecurity(op.security, [...opPath, 'security']);

        const own = checkParameters(op.parameters, [...opPath, 'parameters']);
        if (!shared.complete || !own.complete || item.$ref) continue;
        const declared = new Set([...shared.names, ...own.names]);
        const used = new Set((p.match(/\{[^{}]+\}/g) || []).map(s => s.slice(1, -1)));
        for (const name of used) {
          if (!declared.has(name)) add(opPath, `${label} does not define the path parameter "${name}"`);
        }
        for (const name of own.names) {
          if (!used.has(name)) add([...opPath, 'parameters'], `Path parameter "${name}" is not in the path "${p}"`);
        }
      }
    }

    // Returns the path parameter names, and whether every parameter could be read.
    function checkParameters(list, path) {
      const result = { names: new Set(), complete: true };
      if (list === undefined || list === null) return result;
      if (!Array.isArray(list)) {
        add(path, '"parameters" must be a list');
        result.complete = false;
        return result;
      }
      list.forEach((param, i) => {
        if (isObj(param) && typeof param.$ref === 'string') {
          param = param.$ref.startsWith('#/') ? resolvePointer(spec, param.$ref) : undefined;
          if (!isObj(param) || param.$ref) {
            result.complete = false;
            return;
          }
        } else if (!isObj(param) || !param.name || !param.in) {
          add([...path, i], 'Parameter needs both "name" and "in"');
          result.complete = false;
          return;
        } else if (!isV2 && (param.in === 'body' || param.in === 'formData')) {
          add([...path, i], `"in: ${param.in}" is Swagger 2.0 only: use "requestBody" in OpenAPI 3`);
        } else if (param.in === 'path' && param.required !== true) {
          add([...path, i], `Path parameter "${param.name}" must have "required: true"`);
        }
        if (param.in === 'path') result.names.add(param.name);
      });
      return result;
    }

    function checkResponses(op, opPath, label) {
      const path = [...opPath, 'responses'];
      if (op.responses === undefined || op.responses === null) {
        if (isV2 || !(minor >= 1)) add(opPath, `${label} is missing "responses"`);
        return;
      }
      if (!isObj(op.responses)) {
        add(path, `${label}: "responses" must be a set of status codes`);
        return;
      }
      const codes = Object.keys(op.responses).filter(c => !c.startsWith('x-'));
      if (!codes.length) add(path, `${label} needs at least one response`);
      for (const code of codes) {
        const response = op.responses[code];
        if (!/^([1-5]\d\d|default)$/.test(code) && (isV2 || !/^[1-5]XX$/.test(code))) {
          add([...path, code], `${label}: "${code}" is not a valid status code`);
        } else if (!isObj(response) || (!response.$ref && typeof response.description !== 'string' && !(minor >= 2))) {
          add([...path, code], `${label}: response ${code} is missing "description"`);
        }
      }
    }

    // Every "#/..." reference must point at something. YAML aliases can repeat
    // or nest objects, so each object is visited once.
    const seen = new Set();
    (function walk(node, path, named) {
      if (node === null || typeof node !== 'object' || seen.has(node)) return;
      seen.add(node);
      if (!named && isObj(node) && typeof node.$ref === 'string' && /^#(\/|$)/.test(node.$ref)) {
        if (resolvePointer(spec, node.$ref) === undefined) add([...path, '$ref'], `Reference "${node.$ref}" was not found`);
      }
      for (const k of Object.keys(node)) {
        if (!named && !Array.isArray(node) && (DATA_KEYS.has(k) || k.startsWith('x-'))) continue;
        walk(node[k], [...path, k], !named && NAME_MAPS.has(k) && isObj(node[k]));
      }
    })(spec, [], false);

    return issues.sort((a, b) => a.line - b.line);
  }

  return { parse, isSpec, validate };
});
