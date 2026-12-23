const encoder = new TextEncoder();
const handlePattern = /^[a-z][a-z0-9_]{2,23}$/;
const keyPattern = /^[0-9a-f]{64}$/;
const hexBytes = hex => Uint8Array.from(hex.match(/../g), byte => Number.parseInt(byte, 16));
const domain = "mydrive username v1\n";

function response(data, status = 200) {
    return Response.json(data, {status, headers: {"Cache-Control": "no-store"}});
}

function failure(error, status = 400) {
    return response({ok: false, error}, status);
}

async function readBody(request) {
    const reader = request.body?.getReader();
    if (!reader) throw new Error("Missing request");
    const bytes = new Uint8Array(4096);
    let length = 0;
    while (true) {
        const {done, value} = await reader.read();
        if (done) break;
        if (length + value.length > bytes.length) {
            await reader.cancel();
            throw new Error("Request too large");
        }
        bytes.set(value, length);
        length += value.length;
    }
    return JSON.parse(new TextDecoder("utf-8", {fatal: true}).decode(bytes.subarray(0, length)));
}

async function verify(request, handle) {
    const {message, signature} = await readBody(request);
    if (typeof message !== "string" || typeof signature !== "string" || !/^[0-9a-f]{128}$/.test(signature)) {
        throw new Error("Invalid signature");
    }
    const command = JSON.parse(message);
    if (!command || command.handle !== handle || command.audience !== new URL(request.url).origin || typeof command.actor !== "string" ||
        (command.actor.length !== 64 || !keyPattern.test(command.actor)) || !Number.isSafeInteger(command.revision) || command.revision < 0) {
        throw new Error("Invalid username request");
    }
    const key = await crypto.subtle.importKey("raw", hexBytes(command.actor), "Ed25519", false, ["verify"]);
    if (!await crypto.subtle.verify("Ed25519", key, hexBytes(signature), encoder.encode(domain + message))) {
        throw new Error("Invalid signature");
    }
    return command;
}

function publicProfile(profile) {
    const devices = Object.entries(profile?.devices ?? {})
        .filter(([, name]) => name !== null)
        .map(([id, name]) => ({id, name}));
    return {ok: true, revision: profile?.revision ?? 0, devices};
}

export function change(profile, command) {
    const {action, actor, target, revision} = command;
    if (revision !== (profile?.revision ?? 0)) return {error: "Username changed. Try again.", status: 409};
    if (!profile && action !== "publish") return {error: "Claim this username first.", status: 404};
    let next = profile && structuredClone(profile);
    if (action === "publish") {
        if (typeof command.name !== "string") return {error: "Enter a device name."};
        const name = command.name.trim();
        if (!name || encoder.encode(name).length > 100 || /[\p{Cc}\p{Cf}]/u.test(name)) {
            return {error: "Enter a device name of up to 100 bytes."};
        }
        next ??= {owner: actor, devices: {}, revision: 0};
        if (next.owner !== actor && !Object.hasOwn(next.devices, actor)) {
            return {error: "Username is taken. Ask its owner to allow this device or choose another.", status: 403};
        }
        next.devices[actor] = name;
    } else if (action === "hide") {
        if (next.devices[actor] == null) return {unchanged: true};
        next.devices[actor] = null;
    } else if (action === "allow" || action === "revoke") {
        if (next.owner !== actor) return {error: "Use the device that claimed this username.", status: 403};
        if (typeof target !== "string" || (target.length !== 64 || !keyPattern.test(target)) || target === actor) {
            return {error: "Choose another paired device."};
        }
        if (action === "revoke") delete next.devices[target];
        else if (!Object.hasOwn(next.devices, target)) {
            if (Object.keys(next.devices).length >= 16) return {error: "This username already has 16 devices."};
            next.devices[target] = null;
        }
    } else return {error: "Unknown username action."};
    next.revision += 1;
    return {next};
}

export class Username {
    constructor(ctx) {
        this.storage = ctx.storage;
        this.storage.sql.exec("CREATE TABLE IF NOT EXISTS profile (id INTEGER PRIMARY KEY, data TEXT NOT NULL)");
    }

    async fetch(request) {
        const load = () => {
            const row = this.storage.sql.exec("SELECT data FROM profile WHERE id = 1").toArray()[0];
            return row ? JSON.parse(row.data) : null;
        };
        if (request.method === "GET") return response(publicProfile(load()));
        const handle = new URL(request.url).pathname.split("/").at(-1);
        let command;
        try { command = await verify(request, handle); }
        catch { return failure("Could not verify the device signature.", 403); }
        return this.storage.transactionSync(() => {
            const current = load();
            const result = change(current, command);
            if (result.unchanged) return response(publicProfile(current));
            if (!result.next) return failure(result.error, result.status);
            this.storage.sql.exec("INSERT OR REPLACE INTO profile (id, data) VALUES (1, ?)", JSON.stringify(result.next));
            return response(publicProfile(result.next));
        });
    }
}

export default {
    async fetch(request, env) {
        const pathname = new URL(request.url).pathname;
        if (pathname === "/health" && request.method === "GET") return response({ok: true, version: 1});
        const handle = pathname.startsWith("/v1/") && pathname.slice(4);
        if (!handle || !handlePattern.test(handle)) return failure("Username not found.", 404);
        if (request.method !== "GET" && request.method !== "POST") return failure("Method unavailable.", 405);
        const ip = request.headers.get("CF-Connecting-IP") ?? "local";
        const limiter = request.method === "POST" ? env.CHANGES : env.LOOKUPS;
        if (limiter && !(await limiter.limit({key: ip})).success) return failure("Too many requests. Try again in a minute.", 429);
        return env.USERNAMES.get(env.USERNAMES.idFromName(handle)).fetch(request);
    }
};
