import assert from "node:assert/strict";
import {test} from "node:test";
import worker, {Username} from "../src/worker.mjs";

const profile = {data: null, sql: {exec(query, data) {
    statements.push(query.split(" ")[0]);
    if (query.startsWith("INSERT")) profile.data = data;
    return {toArray: () => profile.data ? [{data: profile.data}] : []};
}}, transactionSync: fn => fn()};
const statements = [];
const instance = new Username({storage: profile});
const env = {USERNAMES: {idFromName: id => id, get: () => instance}};
const origin = "https://names.example.test";
const endpoint = "/v1/username";
const hex = bytes => Buffer.from(bytes).toString("hex");
async function device() {
    const {privateKey, publicKey} = await crypto.subtle.generateKey("Ed25519", true, ["sign", "verify"]);
    return {privateKey, id: hex(await crypto.subtle.exportKey("raw", publicKey))};
}
async function sign(device, revision, action, details) {
    const message = JSON.stringify({handle: "username", audience: origin, actor: device.id, revision, action, ...details});
    const signature = hex(await crypto.subtle.sign("Ed25519", device.privateKey, new TextEncoder().encode("mydrive username v1\n" + message)));
    return {message, signature};
}
async function send(body, route = endpoint) {
    return worker.fetch(new Request(origin + route, body ? {method: "POST", body: JSON.stringify(body)} : {}), env);
}

test("signed registration, exact lookup, adding a device, replay and revocation", async () => {
    const owner = await device();
    const phone = await device();
    const stranger = await device();
    const claim = await sign(owner, 0, "publish", {name: "Desk"});
    const invalid = {...claim, message: claim.message.replace("Desk", "Forged")};
    assert.equal((await send(invalid)).status, 403);
    assert.equal((await send(claim, "/v1/another")).status, 403);
    assert.equal((await send(claim)).status, 200);
    statements.length = 0;
    assert.equal((await send(claim)).status, 409);
    assert.deepEqual(statements, ["SELECT"], "A replay should not write a directory record");
    assert.equal((await send(await sign(stranger, 1, "publish", {name: "Wrong"}))).status, 403);

    assert.equal((await send(await sign(owner, 1, "allow", {target: phone.id}))).status, 200);
    const visible = async () => (await (await send()).json()).devices;
    statements.length = 0;
    assert.deepEqual(await visible(), [{id: owner.id, name: "Desk"}]);
    assert.deepEqual(statements, ["SELECT"], "Exact lookup must only read once");
    assert.equal((await send(await sign(phone, 2, "publish", {name: "Phone"}))).status, 200);
    assert.equal((await visible()).length, 2);
    assert.equal((await send(await sign(phone, 3, "revoke", {target: owner.id}))).status, 403);
    assert.equal((await send(await sign(owner, 3, "revoke", {target: phone.id}))).status, 200);
    assert.equal((await send(await sign(phone, 4, "publish", {name: "Phone"}))).status, 403);
    assert.equal((await send(await sign(owner, 4, "hide"))).status, 200);
    assert.deepEqual(await visible(), []);
    assert.equal((await send(await sign(stranger, 5, "publish", {name: "Wrong"}))).status, 403);
    assert.equal((await send(undefined, "/v1")).status, 404);
});
