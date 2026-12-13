#!/usr/bin/osascript -l JavaScript

ObjC.import('CoreWLAN');
ObjC.import('Foundation');
ObjC.import('SystemConfiguration');
ObjC.import('signal');
ObjC.import('stdlib');
ObjC.import('unistd');

// --- [CONSTANTS] -----------------------------------------------------------------------

const BAND_LABELS = { 1: '2.4GHz', 2: '5GHz', 3: '6GHz' };
const CHANNEL_WIDTHS = { 1: 20, 2: 40, 3: 80, 4: 160 };
const INTERFACE_MODES = ['none', 'station', 'ibss', 'hostAP'];
const SEVERITY_LABELS = ['none', 'low', 'moderate', 'high', 'severe'];
const PHY_LABELS = ['none', '802.11a', '802.11b', '802.11g', '802.11n', '802.11ac', '802.11ax', '802.11be'];
const PHY_PRIORITY = [7, 6, 5, 4, 3, 1, 2];
const ATOMIC_SECURITIES = [12, 11, 14, 9, 4, 7, 2, 6, 1, 0];
const SECURITY_LABELS = ['none', 'wep', 'wpaPersonal', 'wpaPersonalMixed', 'wpa2Personal', 'personal', 'dynamicWEP', 'wpaEnterprise', 'wpaEnterpriseMixed', 'wpa2Enterprise', 'enterprise', 'wpa3Personal', 'wpa3Enterprise', 'wpa3Transition', 'owe', 'oweTransition'];
const FIVE_GHZ_STARTS = { 160: [36, 100, 149], 80: [36, 52, 100, 116, 132, 149, 165], 40: [36, 44, 52, 60, 100, 108, 116, 124, 132, 140, 149, 157, 165, 173] };
const CANDIDATE_SPECS = [
    { band: 1, width: 20, starts: [1, 6, 11], slots: { ghz24Width20: null } },
    { band: 2, width: 80, starts: FIVE_GHZ_STARTS[80], slots: { ghz5NonDfsWidth80: false, ghz5DfsWidth80: true } },
    { band: 2, width: 160, starts: FIVE_GHZ_STARTS[160], slots: { ghz5NonDfsWidth160: false, ghz5DfsWidth160: true } },
    { band: 3, width: 160, starts: [5, 37, 69, 101, 133, 165, 197], slots: { ghz6Width160: null } },
];
const CLI_FLAGS = new Map([
    ['-h', 'help'],
    ['--help', 'help'],
    ['-i', 'iface'],
    ['--interface', 'iface'],
    ['--no-scan', 'none'],
    ['--cached', 'cached'],
    ['-w', 'watch'],
    ['--watch', 'watch'],
]);
const CLI_MODES = { none: 'none', cached: 'cached', watch: 'none' };
const CLI_VALUES = new Set(['iface', 'watch']);

// --- [ERRORS] --------------------------------------------------------------------------

const wifiError = (exitCode, message) => Object.assign(new Error(message), { exitCode });

// --- [SERVICES] ------------------------------------------------------------------------

const airPort = (store, target) => {
    const raw = store ? $.SCDynamicStoreCopyValue(store, $.SCDynamicStoreKeyCreateNetworkInterfaceEntity(null, $.kSCDynamicStoreDomainState, $(target), $.kSCEntNetAirPort)) : null;
    return raw ? ObjC.castRefToObject(raw) : null;
};

const snapshot = (ctx, scanMode, assoc) => {
    const { iface, hardwareAddress, supports6GHz, store, defaults } = ctx;
    const name = nsStr(iface.interfaceName) ?? 'unknown';
    const powerOn = Boolean(iface.powerOn);
    const cwMode = Number(iface.interfaceMode);
    const cwPhy = Number(iface.activePHYMode);
    const effectiveMode = powerOn ? scanMode : 'none';
    const channel = channelFromCW(iface.wlanChannel);
    const associated = powerOn && cwMode !== 0 && channel !== null;
    const activeKey = associated ? `${channel.band}|${channel.number}|${channel.widthMHz}` : '';
    const rssi = associated ? nonZero(Number(iface.rssiValue)) : null;
    const noise = associated ? nonZero(Number(iface.noiseMeasurement)) : null;
    const station = airPort(store, name);
    const awdl = airPort(store, 'awdl0');
    const joined = at(station, 'AutoJoinTimestamp', Number);
    const bssid = nsStr(iface.bssid);
    const cwSec = Number(iface.security);
    const directSsid = nsStr(iface.ssid);
    const cacheHit = effectiveMode === 'none' && assoc !== null && assoc.channelKey === activeKey && assoc.joined === joined && assoc.bssid === bssid && assoc.ssid === directSsid && assoc.sec === cwSec && assoc.phy === cwPhy;

    const survey = () => {
        const scanErr = Ref();
        const scanned = effectiveMode === 'active' ? nonNil(iface.scanForNetworksWithNameError($(), scanErr)) : nonNil(iface.cachedScanResults);
        if (effectiveMode === 'active' && !scanned) {
            throw wifiError(1, `${name}: scan failed: ${nsStr(scanErr[0]?.localizedDescription) ?? 'scan failed'}`);
        }
        const rawNetworks = nsArray(scanned?.allObjects);
        const target = associated ? bssid?.toLowerCase() : undefined;
        const direct = target
            ? rawNetworks.find((network) => {
                  const networkChannel = nonNil(network.wlanChannel);
                  return networkChannel !== null && cwKey(networkChannel) === activeKey && nsStr(network.bssid)?.toLowerCase() === target;
              })
            : undefined;
        const dedupe = effectiveMode === 'cached';
        const parsed = effectiveMode === 'none' ? [] : rawNetworks.map((net) => observeNetwork(net, dedupe)).filter(Boolean);
        const preference = ({ network, noise: networkNoise, rssi: signal }) => (network === direct ? Infinity : (networkNoise === 0 ? 0 : 1000) + signal);
        const unique = dedupe ? [...new Map(parsed.sort((left, right) => preference(left) - preference(right)).map((item) => [JSON.stringify([item.ssid, item.channel.band, item.channel.number, item.channel.widthMHz]), item])).values()] : parsed;
        const obsList = unique.sort((a, b) => b.rssi - a.rssi);
        const pool = effectiveMode === 'none' ? rawNetworks : obsList.map((item) => item.network);
        const directIdx = direct === undefined ? -1 : pool.indexOf(direct);
        const hitIdx =
            directIdx >= 0 || !associated
                ? directIdx
                : pool.reduce(
                      (best, net, index) => {
                          const cw = nonNil(net.wlanChannel);
                          if (!cw || cwKey(cw) !== activeKey) {
                              return best;
                          }
                          const netSsid = nsStr(net.ssid);
                          if (directSsid !== null) {
                              return netSsid === directSsid && best.score >= 0 ? { index, score: -1 } : best;
                          }
                          const delta = rssi === null ? 0 : Math.abs(Number(net.rssiValue) - rssi);
                          if (delta > 15 || (cwSec >= 0 && cwSec < SECURITY_LABELS.length && !net.supportsSecurity(cwSec)) || (cwPhy !== 0 && !net.supportsPHYMode(cwPhy))) {
                              return best;
                          }
                          const score = (netSsid ? 0 : 1000) + (Number(net.noiseMeasurement) === 0 ? 100 : 0) + delta;
                          return score < best.score ? { index, score } : best;
                      },
                      { index: -1, score: Infinity },
                  ).index;
        const hitNet = hitIdx >= 0 && effectiveMode === 'none' ? rawNetworks[hitIdx] : null;
        const match = hitNet ? observeNetwork(hitNet) : (obsList[hitIdx] ?? null);
        return {
            state: { channelKey: activeKey, joined, bssid, ssid: directSsid, sec: cwSec, phy: cwPhy, match },
            observations: obsList,
            matchedIdx: effectiveMode === 'none' ? -1 : hitIdx,
        };
    };
    const { state, observations, matchedIdx } = cacheHit ? { state: assoc, observations: [], matchedIdx: -1 } : survey();

    const { match } = state;
    const currentChannel = match?.channel ?? channel;
    const ownSsid = directSsid ?? match?.ssid ?? null;
    const ssidSource = [directSsid !== null && 'direct', ownSsid !== null && (effectiveMode === 'active' ? 'scanMatch' : 'cacheMatch'), 'unavailable'].find(Boolean);
    const link = associated
        ? {
              rssi,
              noise,
              snr: rssi !== null && noise !== null ? rssi - noise : null,
              txRateMbps: posNum(Number(iface.transmitRate)),
              mcsIndex: Number(iface.mcsIndex),
              nss: posNum(Number(iface.numberOfSpatialStreams)),
              maxLinkSpeedMbps: posNum(Number(iface.maximumLinkSpeed)),
              apMaxNss: posNum(Number(iface.maxNSSSupportedForAP)),
          }
        : {};
    const current = compactObject({
        name,
        powerOn,
        serviceActive: Boolean(iface.serviceActive),
        mode: INTERFACE_MODES[cwMode] ?? 'unknown',
        ssid: ownSsid,
        ssidSource,
        ssidRedacted: associated && directSsid === null,
        bssid,
        hardwareAddress,
        countryCode: nsStr(iface.countryCode),
        phyMode: PHY_LABELS[cwPhy] ?? 'unknown',
        security: SECURITY_LABELS[cwSec] ?? 'unknown',
        powerSave: powerOn ? Boolean(iface.powerSaveModeEnabled) : null,
        supports6GHz,
        channel: channelJSON(currentChannel),
        ...link,
        ...match?.beacon,
    });
    const awdlRealTimeMode = at(awdl, 'AWDLRealTimeMode', Boolean) ?? at(station, 'AWDLRealTimeMode', Boolean);
    const airPlayActive = at(station, 'AirPlay', Boolean) ?? at(awdl, 'AirPlay', Boolean);
    const bluetoothPaging = at(station, 'BluetoothPagingInProgress ', Boolean) ?? at(station, 'BluetoothPagingInProgress', Boolean);
    const coexistence = compactObject({ airDropMode: nsStr(defaults.stringForKey('DiscoverableMode')), awdlRealTimeMode, airPlayActive, bluetoothAudioInUse: at(station, 'BluetoothAudioInUse', Boolean), bluetoothPaging, ccaDesenseUsbPresence: at(station, 'SmartCCADesenseUSBPresence', Boolean) });
    return { report: compactObject({ scanMode: effectiveMode, current, coexistence }), assoc: state, effectiveMode, observations, matchedIdx, ownSsid, channel: currentChannel, rssi, bssColor: match?.bssColor ?? null };
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const nonNil = (value) => (value && !value.isNil() ? value : null);
const nsStr = (value) => nonNil(value)?.js ?? null;
const nonZero = (value) => (value === 0 ? null : value);
const posNum = (value) => (value > 0 ? value : null);
const nsArray = (array) => (nonNil(array) ? Array.from({ length: Number(array.count) }, (_, index) => array.objectAtIndex(index)) : []);
const objAt = (dict, key) => nonNil(nonNil(dict)?.objectForKey(key));
const at = (dict, key, coerce) => {
    const value = objAt(dict, key);
    return value ? coerce(value.js) : null;
};
const compactObject = (fields) => {
    const keys = Object.keys(fields).toSorted();
    return Object.fromEntries(keys.flatMap((key) => (fields[key] === null || fields[key] === undefined ? [] : [[key, fields[key]]])));
};
const writeFd = (fd, text) => {
    const data = $(text).dataUsingEncoding($.NSUTF8StringEncoding);
    return Number($.write(fd, data.bytes, data.length)) === Number(data.length);
};
const packWords = (length, ...writes) => {
    const bytes = new Uint8Array(length);
    const view = new DataView(bytes.buffer);
    Array.from({ length: writes.length / 3 }, (_, idx) => idx * 3).forEach((pos) => {
        view[`set${String(writes[pos + 1])}`](writes[pos], writes[pos + 2], true);
    });
    return $(String.fromCharCode(...bytes)).dataUsingEncoding($.NSISOLatin1StringEncoding);
};

const cwKey = (cw) => `${Number(cw.channelBand)}|${Number(cw.channelNumber)}|${CHANNEL_WIDTHS[Number(cw.channelWidth)] ?? 0}`;
const makeChannel = ({ band, number, widthMHz, htOffset }) => {
    const step = widthMHz / 5;
    const fiveStart = band === 2 ? (FIVE_GHZ_STARTS[widthMHz] ?? []).find((lo) => number >= lo && number <= lo + step - 4) : undefined;
    const base6 = Math.floor((number - 1) / step) * step + 1;
    const span =
        [
            [band === 1 && widthMHz === 20 && number >= 1 && number <= 14, [Math.max(1, number - 2), Math.min(14, number + 2)]],
            [band === 1 && widthMHz === 40 && (htOffset === 1 || (htOffset === null && number >= 1 && number <= 4)), [Math.max(1, number - 2), Math.min(14, number + 6)]],
            [band === 1 && widthMHz === 40 && (htOffset === 3 || (htOffset === null && number >= 10 && number <= 14)), [Math.max(1, number - 6), Math.min(14, number + 2)]],
            [(band === 2 || band === 3) && widthMHz === 20 && number >= 1, [number, number]],
            [fiveStart !== undefined, [fiveStart ?? 0, (fiveStart ?? 0) + step - 4]],
            [band === 3 && widthMHz >= 40 && number >= 1, [base6, base6 + step - 4]],
        ].find(([hit]) => hit)?.[1] ?? null;
    const inDfs = span === null ? number >= 52 && number <= 144 : span[0] <= 144 && span[1] >= 52;
    return { band, number, widthMHz, span, dfs: band === 2 && inDfs };
};

const channelFromCW = (cw, htOffset = null) => (nonNil(cw) ? makeChannel({ band: Number(cw.channelBand), number: Number(cw.channelNumber), widthMHz: CHANNEL_WIDTHS[Number(cw.channelWidth)] ?? 0, htOffset }) : null);
const channelOverlaps = (lhs, rhs) => lhs.band === rhs.band && (lhs.span === null || rhs.span === null ? lhs.number === rhs.number : lhs.span[0] <= rhs.span[1] && rhs.span[0] <= lhs.span[1]);
const channelJSON = (ch) => (ch ? compactObject({ band: BAND_LABELS[ch.band] ?? 'unknown', number: ch.number, widthMHz: ch.widthMHz, spanLow: ch.span === null ? null : ch.span[0], spanHigh: ch.span === null ? null : ch.span[1], dfs: ch.dfs }) : null);
const candidateJSON = (item) => (item ? compactObject({ channel: channelJSON(item.block), overlappingCount: item.metrics.count, strongestOverlapRssi: item.metrics.strongest, aggregateOverlapRssi: item.metrics.aggregate, severity: SEVERITY_LABELS[item.metrics.rank] }) : null);

const observeNetwork = (network, requireSsid = false) => {
    const cw = nonNil(network.wlanChannel);
    const ssid = nsStr(network.ssid);
    if (!cw || (requireSsid && !ssid)) {
        return null;
    }
    const record = nonNil(network.scanRecord);
    const qbss = objAt(record, 'QBSS_LOAD_IE');
    const heOp = objAt(record, 'HE_OP_IE');
    const channelUtilPct = at(qbss, 'QBSS_CHAN_UTIL', (val) => (Number(val) >= 0 && Number(val) <= 255 ? Math.round((Number(val) * 100) / 255) : null));
    const stationCount = at(qbss, 'QBSS_STA_COUNT', (val) => (Number(val) >= 0 ? Number(val) : null));
    const bssColor = objAt(heOp, 'BSS_COLOR_DISABLED')?.js ? null : at(heOp, 'BSS_COLOR', (val) => (Number(val) >= 1 && Number(val) <= 63 ? Number(val) : null));
    const roam = [((at(record, 'CAPABILITIES', Number) ?? 0) & (1 << 12)) === 0 ? null : 'k', objAt(objAt(record, 'EXT_CAPS'), 'BSS_TRANS_MGMT')?.js ? 'v' : null, objAt(record, 'MOBILITY_DOMAIN_IE') === null ? null : 'r'].filter(Boolean);
    const rnrChans = nsArray(objAt(objAt(record, 'RNR_IE'), 'NEIGHBOR_AP_INFO_LIST')).map((entry) => at(entry, 'CHANNEL', Number));
    const rnr = [...new Set(rnrChans.filter((ch) => ch !== null && ch > 0))].toSorted((a, b) => a - b);
    const mlo = Boolean(objAt(record, 'MLO_CONNECTION')?.js) || objAt(record, 'EHT_OP_IE') !== null || objAt(record, 'EHT_OP') !== null;
    const beacon = compactObject({ channelUtilPct, stationCount, bssColor, roam: roam.length === 0 ? null : roam, rnrChannels: rnr.length === 0 ? null : rnr, mlo: mlo ? true : null, emlsr: objAt(record, 'EMLSR_CONNECTION')?.js ? true : null });
    return { network, ssid, rssi: Number(network.rssiValue), noise: Number(network.noiseMeasurement), channel: channelFromCW(cw, at(objAt(record, 'HT_IE'), 'HT_SECONDARY_CHAN_OFFSET', Number)), bssColor, beacon };
};

const evaluateOverlap = (rssis) => {
    if (rssis.length === 0) {
        return { count: 0, strongest: null, aggregate: null, rank: 0 };
    }
    const strongest = Math.max(...rssis);
    const aggregate = Math.round(10 * Math.log10(rssis.reduce((sum, val) => sum + 10 ** (val / 10), 0)));
    const rank = 1 + [strongest >= -82 || aggregate >= -82, strongest >= -72 || aggregate >= -72, strongest >= -62 || aggregate >= -58].filter(Boolean).length;
    return { count: rssis.length, strongest, aggregate, rank };
};

const watchWifi = (ctx, watchMs) => {
    $.signal(2, 1);
    $.signal(15, 1);
    ObjC.bindFunction('kqueue', ['int', []]);
    ObjC.bindFunction('kevent', ['int', ['int', 'void*', 'int', 'void*', 'int', 'void*']]);
    const kq = $.kqueue();
    if (kq < 0) {
        throw wifiError(1, 'cannot create Wi-Fi watch queue');
    }
    try {
        const changes = packWords(64, 0, 'BigUint64', 2n, 8, 'Int16', -6, 10, 'Uint16', 1, 32, 'BigUint64', 15n, 40, 'Int16', -6, 42, 'Uint16', 1);
        if ($.kevent(kq, changes.bytes, 2, null, 0, null) < 0) {
            throw wifiError(1, 'cannot register Wi-Fi watch signals');
        }
        const ev = $.NSMutableData.dataWithLength(32);
        const ts = packWords(16, 0, 'BigInt64', BigInt(Math.floor(watchMs / 1000)), 8, 'BigInt64', BigInt((watchMs % 1000) * 1_000_000));
        const cache = { assoc: null };
        Iterator.from({
            next() {
                const { assoc, report } = snapshot(ctx, 'none', cache.assoc);
                cache.assoc = assoc;
                return { done: false, value: report };
            },
        }).some((report) => {
            if (!writeFd(1, `${JSON.stringify(report)}\n`)) {
                return true;
            }
            const events = $.kevent(kq, null, 0, ev.bytes, 1, ts.bytes);
            if (events < 0) {
                throw wifiError(1, 'cannot wait for Wi-Fi watch signals');
            }
            return events > 0;
        });
    } finally {
        $.close(kq);
    }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

globalThis.run = (argv) => {
    $.signal(13, 1);
    try {
        const modeFlag = argv.find((arg, index) => CLI_MODES[CLI_FLAGS.get(arg)] !== undefined && !CLI_VALUES.has(CLI_FLAGS.get(argv[index - 1])));
        const steps = argv
            .map((arg, index) => {
                const flag = CLI_FLAGS.get(arg);
                const pending = CLI_VALUES.has(CLI_FLAGS.get(argv[index - 1])) ? argv[index - 1] : undefined;
                const ms = Number(arg);
                return [
                    [pending !== undefined && arg.startsWith('-'), { error: `missing value for ${pending}` }],
                    [CLI_FLAGS.get(pending) === 'iface', { interfaceName: arg }],
                    [CLI_FLAGS.get(pending) === 'watch' && Number.isInteger(ms) && ms > 0, { watchMs: ms }],
                    [pending !== undefined, { error: `invalid value for ${pending}: ${arg}` }],
                    [flag === undefined, { error: `unknown option ${arg}` }],
                    [CLI_MODES[flag] !== undefined && arg !== modeFlag, { error: `conflicting options ${modeFlag} ${arg}` }],
                    [flag === 'help', { help: true }],
                    [CLI_MODES[flag] !== undefined, { scanMode: CLI_MODES[flag] }],
                    [true, {}],
                ].find(([hit]) => hit)[1];
            })
            .concat(CLI_VALUES.has(CLI_FLAGS.get(argv.at(-1))) ? [{ error: `missing value for ${argv.at(-1)}` }] : []);
        const { help, error, interfaceName, watchMs, scanMode } = Object.assign({ scanMode: 'active', interfaceName: null, watchMs: null }, ...steps.slice(0, steps.findIndex((step) => step.help || step.error !== undefined) + 1 || steps.length));
        if (help) {
            writeFd(
                1,
                'Usage: wifi.js [--no-scan | --cached | --watch <ms>] [-i|--interface <name>] [-h|--help]\n  --no-scan | --cached  Radio/coexistence or cached spectrum (default: active)\n  -w, --watch MS        Stream compact NDJSON snapshots every MS ms\n  -i, --interface NAME  Wi-Fi interface name (default: primary)\n',
            );
            $.exit(0);
        }
        if (error !== undefined) {
            throw wifiError(2, error);
        }

        const client = $.CWWiFiClient.sharedWiFiClient;
        const selected = nonNil(interfaceName === null ? client.interface : client.interfaceWithName($(interfaceName)));
        if (!selected) {
            throw wifiError(1, `${interfaceName === null ? 'no Wi-Fi interface' : `${interfaceName}: interface not found`} (available: ${nsArray(client.interfaceNames).map(nsStr).join(', ')})`);
        }
        const supChannels = nsArray(nonNil(selected.supportedWLANChannels)?.allObjects);
        const ctx = { iface: selected, hardwareAddress: nsStr(selected.hardwareAddress), supports6GHz: supChannels.some((cw) => Number(cw.channelBand) === 3), store: $.SCDynamicStoreCreate(null, $('wifi.js'), null, null), defaults: $.NSUserDefaults.alloc.initWithSuiteName('com.apple.sharingd') };

        if (watchMs !== null) {
            watchWifi(ctx, watchMs);
            $.exit(0);
        }

        const result = snapshot(ctx, scanMode, null);
        if (result.effectiveMode === 'none') {
            writeFd(1, `${JSON.stringify(result.report, null, 2)}\n`);
            $.exit(0);
        }
        const classified = result.observations.map((entry, index) => {
            const matches = index === result.matchedIdx;
            const own = matches || (result.ownSsid !== null && entry.ssid === result.ownSsid);
            const overlaps = !own && result.channel !== null && channelOverlaps(result.channel, entry.channel);
            const coPrimary = overlaps && result.channel.number === entry.channel.number;
            const phyMode = PHY_LABELS[PHY_PRIORITY.find((code) => entry.network.supportsPHYMode(code)) ?? 0];
            const security = SECURITY_LABELS[ATOMIC_SECURITIES.find((code) => entry.network.supportsSecurity(code)) ?? -1] ?? 'unknown';
            const channel = channelJSON(entry.channel);
            const row = compactObject({ ssid: entry.ssid, channel, rssi: entry.rssi, noise: nonZero(entry.noise), phyMode, security, matchesCurrent: matches, ownNetwork: own, overlapsCurrent: overlaps, coPrimaryCurrent: coPrimary, ...entry.beacon });
            const roam = own && !matches ? compactObject({ channel, rssi: entry.rssi, rssiDelta: result.rssi === null ? null : entry.rssi - result.rssi, phyMode, channelUtilPct: entry.beacon.channelUtilPct, stationCount: entry.beacon.stationCount, bssColor: entry.beacon.bssColor, roam: entry.beacon.roam }) : null;
            return { row, roam, own, overlaps, channel: entry.channel, rssi: entry.rssi, coPrimary, colorCollision: overlaps && result.bssColor !== null && entry.bssColor === result.bssColor };
        });
        const supported = new Set(supChannels.map(cwKey));
        const interferers = classified.filter((item) => !item.own);
        const ranked = CANDIDATE_SPECS.flatMap(({ band, width, starts }) => starts.filter((num) => supported.has(`${band}|${num}|${width}`)).map((num) => makeChannel({ band, number: num, widthMHz: width, htOffset: null })))
            .map((block) => ({ block, metrics: evaluateOverlap(interferers.filter((item) => channelOverlaps(item.channel, block)).map((item) => item.rssi)) }))
            .toSorted(
                (a, b) => a.block.band - b.block.band || a.metrics.rank - b.metrics.rank || (a.metrics.aggregate ?? -Infinity) - (b.metrics.aggregate ?? -Infinity) || a.metrics.count - b.metrics.count || Number(a.block.dfs) - Number(b.block.dfs) || b.block.widthMHz - a.block.widthMHz || a.block.number - b.block.number,
            );
        const recommendations = compactObject(Object.fromEntries(CANDIDATE_SPECS.flatMap(({ band, width, slots }) => Object.entries(slots).map(([key, dfs]) => [key, candidateJSON(ranked.find(({ block }) => block.band === band && block.widthMHz === width && (dfs === null || block.dfs === dfs)))]))));
        const ov = evaluateOverlap(classified.filter((item) => item.overlaps).map((item) => item.rssi));
        const coPrimaryCount = classified.filter((item) => item.coPrimary).length;
        const bssColorCollisionCount = classified.filter((item) => item.colorCollision).length;
        const counts = { scanCount: classified.length, overlappingCount: ov.count, coPrimaryCount, strongestOverlapRssi: ov.strongest, aggregateOverlapRssi: ov.aggregate, overlapSeverity: SEVERITY_LABELS[ov.rank], bssColorCollisionCount };
        const spectrum = compactObject({ ...counts, recommendations, roamCandidates: classified.map((item) => item.roam).filter(Boolean), candidates: ranked.map(candidateJSON), networks: classified.map((item) => item.row) });
        writeFd(1, `${JSON.stringify(compactObject({ ...result.report, spectrum }), null, 2)}\n`);
        $.exit(0);
    } catch (error) {
        writeFd(2, `error: ${Error.isError(error) ? error.message : JSON.stringify(error)}\n`);
        $.exit(error && typeof error.exitCode === 'number' ? error.exitCode : 1);
    }
};
