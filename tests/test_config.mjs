import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';
const rules = readFileSync(new URL('../src/daemon/config.js', import.meta.url), 'utf8');
const command = vm.runInNewContext(rules + '\nconfigCommand');
const banner = 'config@airbanner7', voice = 'config@airvoice7';
const b = '{"banner":{"top_offset_ratio":0.9,"show_title":false,"font_size":15},"apps":{"com.apple.mobilecal":{"show_title":true}}}';
const v = '{"asrUrl":"https://example.org/asr","asrApiKey":"dummy","asrModel":"test","llmUrl":"https://example.org/llm","llmApiKey":"","llmModel":"test","wakePrefixes":["问一下"],"timeoutMs":15000}';
for (const [account, file] of [[banner,b],[voice,v]]) {
    for (const query of ['你好','apps','get']) assert.equal(command(account, query, file).reply, file);
    assert.deepEqual(JSON.parse(command(account,file,file).write), JSON.parse(file));
    for (const input of ['{}','[]','null','true','42','"abc"','{broken','{"bad":1}',account === voice ? b : v]) {
        const result = command(account,input,file);
        assert.ok(result.error && !result.write && !result.reply, input);
    }
}
assert.equal(command('other','get',v), null);
assert.equal(JSON.parse(command(voice,'{"timeoutMs":500}',v).write).asrApiKey,'dummy');
assert.equal(JSON.parse(command(banner,'{"banner":{"font_size":8}}',b).write).banner.font_size,8);
for (const invalid of [{timeoutMs:0},{asrApiKey:1},{wakePrefixes:[3]},{llmUrl:"bad"}])
    assert.ok(command(voice,JSON.stringify(invalid),v).error);
for (const invalid of [{banner:{top_offset_ratio:1.01}},{banner:{show_title:1}},{apps:{'com.test':{font_size:-1}}}])
    assert.ok(command(banner,JSON.stringify(invalid),b).error);

const deepseek = 'deepseek@airimessage7';
const dsEmpty = JSON.stringify({
    llmUrl: 'https://api.deepseek.com',
    llmApiKey: '',
    llmModel: 'deepseek-flash'
}, null, 2);
const dsWithKey = JSON.stringify({
    llmUrl: 'https://api.deepseek.com',
    llmApiKey: 'sk-test-123456',
    llmModel: 'deepseek-flash'
}, null, 2);

/* Empty llmApiKey: any non-{...} message returns raw config text */
for (const query of ['你好', '帮我算一下 $x^2=4$', 'get', '[1,2,3]', 'true']) {
    const res = command(deepseek, query, dsEmpty);
    assert.equal(res.reply, dsEmpty);
    assert.equal(res.write, undefined);
    assert.equal(res.callDeepSeek, undefined);
    assert.equal(res.error, undefined);
}
const dsWhitespaceKey = JSON.stringify({
    llmUrl: 'https://api.deepseek.com',
    llmApiKey: '   ',
    llmModel: 'deepseek-flash'
}, null, 2);
assert.equal(command(deepseek, 'hello', dsWhitespaceKey).reply, dsWhitespaceKey);

/* Non-empty llmApiKey: non-{...} message triggers callDeepSeek with exact prompt */
for (const prompt of ['请推导一元二次方程求根公式', '  带前后空格的提问  ', '[1, 2, 3]', '"quoted"', '{broken']) {
    const res = command(deepseek, prompt, dsWithKey);
    assert.equal(res.callDeepSeek, true);
    assert.deepEqual(JSON.parse(JSON.stringify(res.config)), JSON.parse(dsWithKey));
    assert.equal(res.prompt, prompt);
    assert.equal(res.write, undefined);
    assert.equal(res.reply, undefined);
    assert.equal(res.error, undefined);
}

/* Valid {...} patches merge with current config and preserve untouched fields */
{
    const mergedKey = command(deepseek, '  {"llmApiKey":"sk-updated"}  ', dsEmpty);
    assert.equal(mergedKey.error, undefined);
    assert.deepEqual(JSON.parse(mergedKey.write), {
        llmUrl: 'https://api.deepseek.com',
        llmApiKey: 'sk-updated',
        llmModel: 'deepseek-flash'
    });

    const mergedUrlModel = command(deepseek, '{"llmUrl":"http://127.0.0.1:8080/v1/chat/completions","llmModel":"deepseek-reasoner"}', dsWithKey);
    assert.equal(mergedUrlModel.error, undefined);
    assert.deepEqual(JSON.parse(mergedUrlModel.write), {
        llmUrl: 'http://127.0.0.1:8080/v1/chat/completions',
        llmApiKey: 'sk-test-123456',
        llmModel: 'deepseek-reasoner'
    });

    const clearedKey = command(deepseek, '{"llmApiKey":""}', dsWithKey);
    assert.equal(clearedKey.error, undefined);
    assert.equal(JSON.parse(clearedKey.write).llmApiKey, '');
}

/* Reject invalid {...} updates (unknown fields, bad URL, empty model, bad types, NUL, malformed JSON) */
for (const invalidPatch of [
    '{}',
    '{broken}',
    '{"llmModel":"x",}',
    '{"bad":1}',
    '{"api_url":"https://api.deepseek.com"}',
    '{"llmUrl":"https://api.deepseek.com","timeout_sec":60}',
    '{"llmUrl":""}',
    '{"llmUrl":"bad"}',
    '{"llmUrl":"ftp://api.deepseek.com"}',
    '{"llmUrl":"https://bad host/v1"}',
    '{"llmUrl":123}',
    '{"llmUrl":"https://api.deepseek.com\\u0000"}',
    '{"llmApiKey":123}',
    '{"llmApiKey":null}',
    '{"llmApiKey":"sk-\\u0000"}',
    '{"llmModel":""}',
    '{"llmModel":"   "}',
    '{"llmModel":false}',
    '{"llmModel":"deepseek\\u0000"}'
]) {
    const res = command(deepseek, invalidPatch, dsWithKey);
    assert.ok(res.error && !res.write && !res.reply && !res.callDeepSeek, invalidPatch);
}

/* Corrupted or invalid current config file returns error */
assert.ok(command(deepseek, '{"llmModel":"deepseek-chat"}', '{broken').error);
for (const badCurrent of [
    '{broken',
    '[]',
    '{"llmUrl":"bad","llmApiKey":"","llmModel":"deepseek-flash"}',
    '{"llmUrl":"https://api.deepseek.com","llmApiKey":"","llmModel":""}',
    '{"llmUrl":"https://api.deepseek.com","llmApiKey":"","llmModel":"deepseek-flash","extra":1}'
]) {
    const res = command(deepseek, 'hello', badCurrent);
    assert.ok(res.error && !res.reply && !res.callDeepSeek && !res.write, badCurrent);
}

/* #225 Req 3: hasImages 4th argument bypasses JSON config parsing for multimodal DeepSeek requests */
{
    assert.equal(command(deepseek, '', dsEmpty, true).reply, dsEmpty);
    assert.equal(command(deepseek, '描述这张图片', dsEmpty, true).reply, dsEmpty);

    for (const imgPrompt of ['', null, '分析这张图', '{broken}', '{"llmModel":"deepseek-chat"}']) {
        const res = command(deepseek, imgPrompt, dsWithKey, true);
        assert.equal(res.callDeepSeek, true);
        assert.deepEqual(JSON.parse(JSON.stringify(res.config)), JSON.parse(dsWithKey));
        assert.equal(res.prompt, typeof imgPrompt === 'string' ? imgPrompt : '');
        assert.equal(res.write, undefined);
        assert.equal(res.reply, undefined);
        assert.equal(res.error, undefined);
    }

    /* hasImages=false preserves normal JSON config update/rejection behavior */
    const patchRes = command(deepseek, '{"llmModel":"deepseek-chat"}', dsWithKey, false);
    assert.equal(JSON.parse(patchRes.write).llmModel, 'deepseek-chat');
    assert.ok(command(deepseek, '{broken}', dsWithKey, false).error);
}

/* Non-config accounts remain ignored */
assert.equal(command('test@airimessage7', 'hello', dsEmpty), null);

console.log('[PASS] configuration accounts, reads, writes, deepseek 3-field + hasImages rules, isolation and rejection');

