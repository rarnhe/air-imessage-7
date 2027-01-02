// ES5, evaluated by JavaScriptCore. Message text is data and never evaluated.
function configCommand(account, input, current, hasImages) {
    "use strict";
    function object(x) { return x !== null && typeof x === "object" && !Array.isArray(x); }
    function string(x) { return typeof x === "string"; }
    function trimStr(x) { return string(x) ? x.replace(/^\s+|\s+$/g, "") : ""; }
    function fits(x, max) {
        return string(x) && x.indexOf("\u0000") < 0 && encodeURIComponent(x).replace(/%../g, "_").length < max;
    }
    function fields(o, check) {
        return object(o) && Object.keys(o).every(function (key) { return check(key, o[key]); });
    }
    function entry(o) {
        return fields(o, function (k, v) {
            switch (k) {
            case "title": case "show_title": return typeof v === "boolean";
            case "font_size": return typeof v === "number" && isFinite(v) && v >= 0;
            case "font_name": return fits(v, 64);
            case "top_offset_ratio": return typeof v === "number" && v >= 0 && v <= 1;
            default: return false;
            }
        });
    }
    function banner(k, v) {
        if (k === "banner") return entry(v);
        return k === "apps" && fields(v, function (name, rule) {
            return (name === "*" || /^[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)+$/.test(name)) &&
                   fits(name, 128) && entry(rule);
        }) && Object.keys(v).length <= 32;
    }
    function voice(k, v) {
        switch (k) {
        case "timeoutMs": case "timeout_ms":
            return typeof v === "number" && v > 0 && v <= 15000 && v === Math.floor(v);
        case "wakePrefixes": case "wake_prefixes":
            return Array.isArray(v) && v.every(function (s) { return string(s) && s.trim().length; });
        case "asrUrl": case "llmUrl": case "asr_url": case "llm_url":
            return string(v) && /^https?:\/\/[^\s/?#]+(?:[/?#]\S*)?$/i.test(v);
        case "asrApiKey": case "llmApiKey": case "asr_api_key": case "llm_api_key":
        case "apiKey": case "api_key": case "asrModel": case "llmModel": case "asr_model": case "llm_model":
            return string(v);
        default: return false;
        }
    }
    function deepseek(k, v) {
        switch (k) {
        case "llmUrl":
            return string(v) && v.indexOf("\u0000") < 0 && /^https?:\/\/[^\s/?#]+(?:[/?#]\S*)?$/i.test(v);
        case "llmApiKey":
            return string(v) && v.indexOf("\u0000") < 0;
        case "llmModel":
            return string(v) && v.indexOf("\u0000") < 0 && trimStr(v).length > 0;
        default: return false;
        }
    }
    function merge(target, changes) {
        Object.keys(changes).forEach(function (k) {
            if (object(changes[k]) && object(target[k]) && Object.keys(changes[k]).length) {
                merge(target[k], changes[k]);
            } else target[k] = changes[k];
        });
    }
    var invalid = {error:"配置格式错误，未修改。"};
    if (account === "deepseek@airimessage7") {
        var withImages = hasImages === true;
        var trimmed = trimStr(input);
        var dsConfig;
        if (!withImages && trimmed.length >= 2 && trimmed.charAt(0) === "{" && trimmed.charAt(trimmed.length - 1) === "}") {
            try {
                var dsPatch = JSON.parse(trimmed);
                if (!fields(dsPatch, deepseek) || !Object.keys(dsPatch).length) return invalid;
                dsConfig = JSON.parse(current);
                if (!object(dsConfig)) return invalid;
                merge(dsConfig, dsPatch);
                return (fields(dsConfig, deepseek) &&
                        string(dsConfig.llmUrl) &&
                        string(dsConfig.llmApiKey) &&
                        string(dsConfig.llmModel))
                    ? {write:JSON.stringify(dsConfig, null, 2)}
                    : invalid;
            } catch (dsErr) {
                return invalid;
            }
        }
        try {
            dsConfig = JSON.parse(current);
            if (!object(dsConfig) || !fields(dsConfig, deepseek) ||
                !string(dsConfig.llmUrl) || !string(dsConfig.llmApiKey) || !string(dsConfig.llmModel)) {
                return {error:"无法读取配置。"};
            }
        } catch (dsBadFile) {
            return {error:"无法读取配置。"};
        }
        if (trimStr(dsConfig.llmApiKey).length === 0) {
            return {reply:current};
        }
        return {callDeepSeek:true, config:dsConfig, prompt:string(input) ? input : ""};
    }

    var validate = account === "config@airbanner7" ? banner :
                   account === "config@airvoice7" ? voice : null;
    if (!validate) return null;
    var patch, config;
    try { patch = JSON.parse(input); }
    catch (e) {
        if (/^\s*[\[{"\]]/.test(input)) return invalid;
        try { return object(JSON.parse(current)) ? {reply:current} : invalid; }
        catch (badFile) { return {error:"无法读取配置。"}; }
    }
    try {
        if (!fields(patch, validate) || !Object.keys(patch).length) return invalid;
        config = JSON.parse(current);
        if (!object(config)) return invalid;
        merge(config, patch);
        return fields(config, validate) ? {write:JSON.stringify(config, null, 2)} : invalid;
    } catch (error) { return invalid; }
}
