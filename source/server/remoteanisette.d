module server.remoteanisette;

import core.time : seconds;
import std.algorithm.searching : canFind;
import std.array : join;
import std.datetime.systime;
import std.file : exists, readText;
import std.format : format;
import std.json;
import std.path : buildPath;
import std.process : environment;
import std.string;

import requests;

import slf4d;

import plist;

// Client for classic Anisette v1 servers (GET / returns a JSON object with
// the X-Apple-* and X-Mme-* headers). Those servers run on a Mac, so the
// headers match Apple's platform check, unlike the Android ADI libraries.
//
// Servers are picked automatically. A manual override can be set with
// SIDELOADER_ANISETTE_URL or <config>/anisette_url; set it to "local" (or
// "none") to keep using the local Android ADI libraries instead.

private immutable string[] defaultAnisetteServers = [
    "https://mac-ani.jkcoxson.com",
    "https://ani.iloader.app"
];

private string[string] headersCache;
private long lastFetchUnix = 0;
private string lastUrl;
// The login runs on a worker thread, so this must be shared across threads.
// (D's module-level variables are thread-local by default.)
__gshared string configurationPath;

void setAnisetteConfigurationPath(string path) {
    configurationPath = path;
}

private bool isLocalOnly(string value) {
    auto lower = value.strip().toLower();
    return lower == "local" || lower == "none" || lower == "off";
}

string[] anisetteServerUrls() {
    auto value = environment.get("SIDELOADER_ANISETTE_URL");
    if (value !is null && value.length > 0) {
        if (isLocalOnly(value)) {
            return [];
        }
        return [value.strip()];
    }

    if (configurationPath.length > 0) {
        auto urlFile = configurationPath.buildPath("anisette_url");
        if (exists(urlFile)) {
            auto url = readText(urlFile).strip();
            if (url.length > 0) {
                if (isLocalOnly(url)) {
                    return [];
                }
                return [url];
            }
        }
    }

    return defaultAnisetteServers.dup;
}

bool remoteAnisetteEnabled() {
    return anisetteServerUrls().length > 0;
}

string remoteAnisetteUserAgent() {
    return "akd/1.0 CFNetwork/978.0.7 Darwin/18.7.0";
}

private void fetchHeaders() {
    auto urls = anisetteServerUrls();
    if (urls.length == 0) {
        return;
    }

    auto log = getLogger();
    Exception lastError;

    foreach (url; urls) {
        try {
            Request request = Request();
            request.sslSetVerifyPeer(false); // FIXME: SSL pin
            request.timeout = 10.seconds;

            auto body = request.get(url).responseBody().data!string();
            auto json = parseJSON(body);
            if (json.type != JSONType.object) {
                throw new Exception("expected a JSON object");
            }

            string[string] headers;
            foreach (key, value; json.object) {
                if (value.type == JSONType.string) {
                    headers[key] = value.str();
                }
            }
            if (!("X-Apple-I-MD" in headers) || !("X-Apple-I-MD-M" in headers)) {
                throw new Exception("the response did not contain X-Apple-I-MD/X-Apple-I-MD-M");
            }

            headersCache = headers;
            lastFetchUnix = Clock.currTime().toUnixTime();
            lastUrl = url;
            log.infoF!"Fetched Anisette headers from %s."(url);
            return;
        } catch (Exception ex) {
            lastError = ex;
            log.warnF!"Anisette server %s failed: %s"(url, ex.msg);
        }
    }

    throw new Exception("Cannot fetch Anisette headers from any server (%s). Last error: %s".format(
        urls.join(", "), lastError is null ? "unknown" : lastError.msg));
}

private void refreshIfNeeded() {
    auto urls = anisetteServerUrls();
    if (urls.length == 0) {
        return;
    }

    auto now = Clock.currTime().toUnixTime();
    if (headersCache.length == 0 || !urls.canFind(lastUrl) || now - lastFetchUnix > 50) {
        fetchHeaders();
    }
}

string[string] remoteAnisetteHeaders() {
    if (!remoteAnisetteEnabled()) {
        return null;
    }
    refreshIfNeeded();
    return headersCache.dup;
}

string remoteAnisetteHeader(string key) {
    if (!remoteAnisetteEnabled()) {
        return null;
    }
    refreshIfNeeded();
    foreach (name, value; headersCache) {
        if (name == key || name.toLower() == key.toLower()) {
            return value;
        }
    }
    return null;
}

string remoteAnisetteClientInfo() {
    return remoteAnisetteHeader("X-MMe-Client-Info");
}

// The "client provided data" dictionary sent inside GrandSlam requests.
Plist remoteAnisetteClientProvidedData() {
    auto headers = remoteAnisetteHeaders();
    PlistDict dict = new PlistDict();
    foreach (key, value; headers) {
        dict[key] = value.pl;
    }

    // Same extras Sideloader already sends with anisette data.
    dict["bootstrap"] = true.pl;
    dict["icscrec"] = true.pl;
    dict["loc"] = "en_US".pl;
    dict["pbe"] = false.pl;
    dict["prkgen"] = true.pl;
    dict["svct"] = "iCloud".pl;

    return dict;
}

// HTTP headers to put on developer/API requests. The remote server already
// provides every Anisette header, including the device identifiers.
string[string] remoteAnisetteHttpHeaders() {
    auto headers = remoteAnisetteHeaders();
    string[string] result;
    foreach (key, value; headers) {
        result[key] = value;
    }
    result["User-Agent"] = remoteAnisetteUserAgent();
    return result;
}