// Run with: node --test tests/
'use strict';
const test = require('node:test');
const assert = require('node:assert');
const { parse, isSpec, validate } = require('../resources/spec-tools.js');

const problems = text => {
  const r = parse(text);
  assert.ok(!r.error, r.error && r.error.message);
  return validate(r.spec, r.lineOf).map(i => `${i.line}: ${i.message}`);
};
// The line that contains the given text, found independently of the parser.
const at = (text, needle) => text.split('\n').findIndex(l => l.includes(needle)) + 1;

const v3 = (paths, extra = '') => `openapi: 3.0.3
info:
  title: T
  version: "1"
${extra}paths:
${paths}`;

test('lines in block YAML, with comments and blank lines', () => {
  const t = '# top\nopenapi: 3.0.3\n\npaths:\n  # note\n  /a:\n\n    get:\n      summary: x\n    "post":\n      summary: y\n  "/b/{id}":\n    get: {}\n';
  const { lineOf } = parse(t);
  assert.equal(lineOf(['paths']), 4);
  assert.equal(lineOf(['paths', '/a']), 6);
  assert.equal(lineOf(['paths', '/a', 'get']), 8);
  assert.equal(lineOf(['paths', '/a', 'post', 'summary']), 11);
  assert.equal(lineOf(['paths', '/b/{id}', 'get']), 13);
  assert.equal(lineOf(['paths', '/a', 'missing']), 6);
});

test('lines in JSON, spaces and tabs, LF and CRLF', () => {
  for (const indent of [2, '\t']) for (const eol of ['\n', '\r\n']) {
    const t = JSON.stringify({ openapi: '3.0.3', paths: { '/a': { get: { tags: ['q', 'r'] }, post: { summary: 'P' } } } }, null, indent);
    const r = parse(t.replace(/\n/g, eol));
    assert.ok(!r.error, r.error && r.error.message);
    assert.equal(r.lineOf(['paths', '/a', 'get']), at(t, '"get"'));
    assert.equal(r.lineOf(['paths', '/a', 'get', 'tags', 1]), at(t, '"r"'));
    assert.equal(r.lineOf(['paths', '/a', 'post', 'summary']), at(t, '"P"'));
  }
});

test('lines with lists, block text, anchors, aliases and merges', () => {
  const t = 'a: &x\n  k: 1\nb: |\n  text: no\n  more\nc:\n  - one\n  - n: 1\n    m: 2\n  - [p,\n     q]\nd:\n  <<: *x\n  z: 3\ne: *x\nf: end\n';
  const { spec, lineOf } = parse(t);
  assert.equal(spec.d.k, 1);
  assert.equal(lineOf(['c', 0]), 7);
  assert.equal(lineOf(['c', 1, 'm']), 9);
  assert.equal(lineOf(['c', 2, 1]), 11);
  assert.equal(lineOf(['d', 'z']), 14);
  assert.equal(lineOf(['d', 'k']), 12);
  assert.equal(lineOf(['e', 'k']), 15);
  assert.equal(lineOf(['f']), 16);
});

test('unquoted dates stay as text', () => {
  assert.equal(parse('example: 2020-01-02').spec.example, '2020-01-02');
});

test('syntax errors report a line', () => {
  assert.equal(parse('a: 1\nb: [1, 2\nc: 3\n').error.line, 3);
  assert.equal(parse('a: 1\na: 2\n').error.line, 2);
  assert.ok(parse('{"a": 1,\n "b": }').spec || parse('{"a": 1,\n "b": }').error);
});

test('only specs are recognised', () => {
  for (const t of ['', 'hello', '- a', '42', 'name: x']) assert.ok(!isSpec(parse(t).spec), t);
  assert.ok(isSpec(parse('swagger: "2.0"').spec));
});

test('valid specs have no problems', () => {
  assert.deepEqual(problems(require('fs').readFileSync(__dirname + '/fixtures/petstore.yaml', 'utf8')), []);
  assert.deepEqual(problems(`swagger: "2.0"
info: { title: T, version: "1" }
definitions: { A: { type: object, properties: { default: { type: string }, $ref: { type: string } } } }
paths:
  /a/{id}:
    parameters: [{ name: id, in: path, required: true, type: string }]
    get: { responses: { default: { description: d, schema: { $ref: '#/definitions/A' } } } }
`), []);
  assert.deepEqual(problems('openapi: 3.1.0\ninfo: { title: T, version: "1" }\nwebhooks: { w: { post: {} } }\n'), []);
});

test('references in examples and extensions are ignored', () => {
  assert.deepEqual(problems(v3(`  /a:
    x-note: { $ref: '#/nope' }
    get:
      responses:
        default:
          description: d
          content: { application/json: { example: { $ref: '#/nope' } } }
`)), []);
});

test('each mistake is reported on its line', () => {
  const t = v3(`  /a/{id}:
    get:
      operationId: same
      responses: {}
    put:
      operationId: same
      parameters:
        - { name: id, in: path }
        - { name: other, in: path, required: true }
        - { in: query }
      responses:
        200: { description: ok }
        "299x": { description: ok }
        "404": {}
    post:
      security: [{ ghost: [] }]
      requestBody:
        content: { application/json: { schema: { $ref: '#/components/schemas/Ghost' } } }
  b: {}
`);
  const found = problems(t);
  for (const [needle, message] of [
    ['    get:', 'does not define the path parameter "id"'],
    ['responses: {}', 'needs at least one response'],
    ['name: id, in: path }', 'must have "required: true"'],
    ['{ in: query }', 'needs both "name" and "in"'],
    ['299x', 'not a valid status code'],
    ['"404"', 'response 404 is missing "description"'],
    ['ghost', 'Security scheme "ghost" is not defined'],
    ['    post:', 'is missing "responses"'],
    ['Ghost', 'Reference "#/components/schemas/Ghost" was not found'],
    ['  b: {}', 'must start with "/"']
  ]) {
    assert.ok(found.some(f => f.startsWith(at(t, needle) + ': ') && f.includes(message)), `${message}\n${found.join('\n')}`);
  }
  assert.ok(found.some(f => f.startsWith(t.split('\n').findLastIndex(l => l.includes('same')) + 1 + ': ') && f.includes('already used by GET')));
});

test('info and version mistakes', () => {
  assert.match(problems('openapi: 3.0\ninfo: { title: T, version: 1.0 }\npaths: {}').join(), /"openapi" must be text.*info.version must be text/);
  assert.match(problems('openapi: "4.0.0"\npaths: {}').join(), /Unsupported openapi version "4.0.0".*Missing "info"/);
  assert.match(problems('swagger: "2.0"\ninfo: {}').join(), /Missing "paths".*missing "title".*missing "version"/);
});

test('wrongly shaped documents never throw', () => {
  const values = ['null', '1', 'x', '[]', '[1]', '{}', '[null]', '{ a: null }', '{ $ref: 1 }', "{ $ref: '#/%' }"];
  const shapes = [v => `info: ${v}`, v => `paths: ${v}`, v => `components: ${v}`, v => `security: ${v}`,
    v => `paths: { /a: ${v} }`, v => `paths: { /a: { get: ${v} } }`, v => `paths: { /a: { get: { responses: ${v}, parameters: ${v}, security: ${v} } } }`,
    v => `paths: { /a: { parameters: [${v}], get: { responses: { 200: ${v} } } } }`, v => `components: { securitySchemes: ${v} }`];
  for (const head of ['openapi: 3.0.3', 'openapi: 3.1.0', 'swagger: "2.0"', 'openapi: null'])
    for (const s of shapes) for (const v of values) assert.doesNotThrow(() => problems(`${head}\n${s(v)}`), `${head} ${s(v)}`);
});

test('recursive aliases do not hang', () => {
  const r = parse('openapi: 3.0.3\nx: &a\n  self: *a\npaths: {}');
  if (!r.error) assert.ok(Array.isArray(validate(r.spec, r.lineOf)));
});

test('a large spec is handled quickly', () => {
  let paths = '';
  for (let i = 0; i < 3000; i++) paths += `  /p${i}:\n    get:\n      responses:\n        "200":\n          description: ok\n`;
  const start = Date.now();
  assert.deepEqual(problems(v3(paths)), []);
  assert.ok(Date.now() - start < 2000, `${Date.now() - start} ms`);
});
