import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/services/fntv/fntv_authorization_script.dart';
import 'package:plezy/services/fntv/fntv_nas_authorization.dart';

void main() {
  var hasNode = false;
  try {
    hasNode = Process.runSync('node', ['--version']).exitCode == 0;
  } catch (_) {
    /* Node is supplied by CI. */
  }
  test('the browser bridge passes only successful same-origin main-frame authorization codes', () async {
    final script = fnTVAuthorizationScript(
      FnTVNasAuthorization(baseUrl: 'https://nas.test', signInUrl: Uri.parse('https://nas.test/signin')),
      'private-handler',
    );
    final result = await Process.run('node', [
      '-e',
      '''
const vm = require('node:vm');
const assert = require('node:assert/strict');
const source = ${jsonEncode(script)};
async function observe({page='https://nas.test', request='/oauthapi/authorize', responseUrl='https://nas.test/oauthapi/authorize',
    status=200, payload={code:0,data:{code:'authorized'}}, frame=false}={}) {
  const captured=[];
  const response={url:responseUrl,status,clone:()=>({text:async()=>JSON.stringify(payload)})};
  const window={fetch:async()=>response,flutter_inappwebview:{callHandler:(handler,code)=>captured.push([handler,code])}};
  window.top=frame?{}:window;
  function Xhr() {}
  Xhr.prototype.open=function() {};
  Xhr.prototype.send=function() {};
  const location={origin:page,href:page+'/signin',protocol:'https:'};
  vm.runInNewContext(source,{window,location,document:{cookie:''},XMLHttpRequest:Xhr,URL,WeakMap});
  assert.equal(await window.fetch(request),response);
  await new Promise(resolve=>setImmediate(resolve));
  return captured;
}
(async()=>{
  assert.deepEqual(await observe(),[['private-handler','authorized']]);
  for (const options of [
    {page:'https://other.test'}, {frame:true}, {request:'/unrelated'},
    {request:'https://other.test/oauthapi/authorize'}, {responseUrl:'https://other.test/oauthapi/authorize'},
    {status:403}, {payload:{code:1,data:{code:'rejected'}}}, {payload:{code:0,data:{code:123}}}
  ]) assert.deepEqual(await observe(options),[]);
})().catch(error=>{process.stderr.write(error.message);process.exitCode=1;});
''',
    ]);
    expect(result.exitCode, 0, reason: result.stderr.toString());
  }, skip: hasNode ? false : 'Node.js executes the native browser bridge fixture');
}
