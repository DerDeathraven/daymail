// Verify the exact public assets without loading a tool or module from the release.
import { createHash, createPublicKey, verify } from "node:crypto";
import { lstatSync, readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";

function requireValid(value, message) {
  if (!value) {
    console.error(message);
    process.exit(1);
  }
}

function decode(value, length) {
  const bytes = Buffer.from(value ?? "", "base64");
  requireValid(bytes.length === length && bytes.toString("base64") === value, "Invalid key or signature encoding");
  return bytes;
}

const [dir, tag, version, digest, publicKey] = process.argv.slice(2);
requireValid(process.argv.length === 7, "Usage: verify-feed.mjs DIR TAG MARKETING_VERSION EXPECTED_SHA256 PUBLIC_KEY_BASE64");
const match = /^daymail-(preview|signed)-([1-9][0-9]*)-([1-9][0-9]*)$/.exec(tag);
requireValid(match && /^[0-9]+\.[0-9]+\.[0-9]+$/.test(version) && /^[a-f0-9]{64}$/.test(digest), "Invalid release metadata");
const key = createPublicKey({
  format: "jwk",
  key: { kty: "OKP", crv: "Ed25519", x: decode(publicKey, 32).toString("base64url") },
});

requireValid(lstatSync(dir).isDirectory(), "Invalid release directory");
const files = readdirSync(dir);
requireValid(files.length === 3 && ["Daymail.dmg", "Daymail.dmg.sha256", "appcast.xml"].every(name => files.includes(name)),
  "Unexpected release assets");
function asset(name, limit) {
  const file = join(dir, name);
  const stat = lstatSync(file);
  requireValid(stat.isFile() && stat.nlink === 1 && stat.size > 0 && stat.size <= limit, "Invalid " + name);
  return readFileSync(file);
}
const archive = asset("Daymail.dmg", 2 ** 31 - 1);
requireValid(createHash("sha256").update(archive).digest("hex") === digest, "Unexpected DMG checksum");
requireValid(asset("Daymail.dmg.sha256", 128).equals(Buffer.from(digest + "  Daymail.dmg\n")), "Invalid checksum file");
const xml = asset("appcast.xml", 8192);
const text = xml.toString("utf8");
const signature = /sparkle:edSignature="([a-zA-Z0-9+/]{86}==)"/.exec(text)?.[1];
const feedSignature = /\nedSignature: ([a-zA-Z0-9+/]{86}==)\n/.exec(text)?.[1];
const build = match[2] + "." + match[3];
const notes = match[1] === "preview"
  ? `Daymail Preview, build ${build}. Apple has not notarized this preview. macOS may block it from opening.`
  : `Daymail build ${build} is signed with Developer ID and notarized by Apple.`;

// Only these bytes and Sparkle's signature trailer are allowed, even for signed XML.
const body = `<?xml version="1.0" encoding="UTF-8"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
  <channel>
    <title>Daymail</title>
    <sparkle:bundleIdentifier>local.daymail.client</sparkle:bundleIdentifier>
    <item>
      <title>${version}</title>
      <sparkle:version>${build}</sparkle:version>
      <sparkle:shortVersionString>${version}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
      <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>
      <description sparkle:format="plain-text">${notes}</description>
      <enclosure url="https://github.com/DerDeathraven/daymail/releases/download/${tag}/Daymail.dmg" length="${archive.length}" type="application/octet-stream" sparkle:edSignature="${signature}"/>
    </item>
  </channel>
</rss>
`;
const trailer = `<!-- sparkle-signatures:
edSignature: ${feedSignature}
length: ${Buffer.byteLength(body)}
-->
`;
requireValid(xml.equals(Buffer.from(body + trailer)), "Unexpected appcast contents");
requireValid(verify(null, Buffer.from(body), key, decode(feedSignature, 64)), "Invalid appcast signature");
requireValid(verify(null, archive, key, decode(signature, 64)), "Invalid DMG signature");
console.log("Verified Daymail release", tag);
