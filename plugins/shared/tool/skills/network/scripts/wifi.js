#!/usr/bin/osascript -l JavaScript

ObjC.import('CoreWLAN');
ObjC.import('Foundation');
ObjC.import('SystemConfiguration');
ObjC.import('signal');
ObjC.import('stdlib');
ObjC.import('unistd');

// --- [VALUES] --------------------------------------------------------------------------

const protocols = ['none', '802.11a', '802.11b', '802.11g', '802.11n', '802.11ac', '802.11ax', '802.11be'];
const securities = ['none', 'wep', 'wpaPersonal', 'wpaPersonalMixed', 'wpa2Personal', 'personal', 'dynamicWEP', 'wpaEnterprise', 'wpaEnterpriseMixed', 'wpa2Enterprise', 'enterprise', 'wpa3Personal', 'wpa3Enterprise', 'wpa3Transition', 'owe', 'oweTransition'];
const widths = [0, 20, 40, 80, 160];
const severities = ['none', 'low', 'moderate', 'high', 'severe'];
const levels = [
    { peak: -82, total: -82 },
    { peak: -72, total: -72 },
    { peak: -62, total: -58 },
];
const unii = [
    [36, 64],
    [100, 144],
    [149, 177],
];
const blocks = new Map(
    widths.slice(2).map((width) => {
        const step = width / 5;
        const ranges = unii.flatMap(([low, high]) => Array.from({ length: (high - low + 4) / step }, (_, index) => [low + index * step, low + (index + 1) * step - 4]));
        return [width, ranges];
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CHANNELS]

const fields = (source) => ({ band: Number(source.channelBand), number: Number(source.channelNumber), widthMHz: widths[source.channelWidth] ?? 0 });
const same = (left, right) => left.band === right?.band && left.number === right.number && left.widthMHz === right.widthMHz;
const overlaps = (left, right) => left.band === right.band && (left.number === right.number || (left.spanLow <= right.spanHigh && right.spanLow <= left.spanHigh));

const spread = (center, radius) => [Math.max(1, center - radius), Math.min(14, center + radius)];
const adjacent = (number, offset) => {
    const secondary = [
        { code: 1, first: 1, last: 4, shift: 2 },
        { code: 3, first: 10, last: 14, shift: -2 },
    ].find(({ code, first, last }) => code === offset || (!present(offset) && first <= number && number <= last));
    return spread(number + secondary?.shift, 4);
};
const bonded = (name, range) => ({ name, channels: new Map([[20, (number) => [number, number]], ...widths.slice(2).map((width) => [width, range(width)])]) });
const bands = [
    { name: 'unknown' },
    {
        name: '2.4GHz',
        channels: new Map([
            [20, (number) => spread(number, 2)],
            [40, adjacent],
        ]),
    },
    bonded('5GHz', (width) => (number) => blocks.get(width).find(([low, high]) => low <= number && number <= high)),
    bonded('6GHz', (width) => (number) => {
        const low = number - ((number - 1) % (width / 5));
        return [low, low + width / 5 - 4];
    }),
];

const present = (value) => value !== undefined && value !== null;
const compact = (object) => {
    const keys = Object.keys(object).filter((key) => present(object[key]) && (typeof object[key] !== 'number' || Number.isFinite(object[key])));
    return Object.fromEntries(keys.sort().map((key) => [key, object[key]]));
};

const describe = ({ band, number, widthMHz }, offset) => {
    const { name, channels } = bands[band] ?? bands[0];
    const [spanLow, spanHigh] = channels?.get(widthMHz)?.(number, offset) ?? [];
    return compact({ band: name, number, widthMHz, spanLow, spanHigh, dfs: band === 2 && (spanLow ?? number) <= 144 && (spanHigh ?? number) >= 52 });
};

// --- [SPECTRUM]

const interference = (neighbors) => {
    const strongestOverlapRssi = neighbors.reduce((peak, [{ rssi }]) => Math.max(peak, rssi), -Infinity);
    const aggregateOverlapRssi = Math.round(10 * Math.log10(Math.sumPrecise(neighbors.values().map(([, power]) => power))));
    const rank = Math.sign(neighbors.length) + levels.filter(({ peak, total }) => strongestOverlapRssi >= peak || aggregateOverlapRssi >= total).length;
    return { rank, overlappingCount: neighbors.length, strongestOverlapRssi, aggregateOverlapRssi };
};

const alternatives = (available, neighbors) => {
    const choices = [
        { band: 1, widthMHz: 20, numbers: [1, 6, 11], slots: { ghz24Width20: false } },
        ...[80, 160].map((widthMHz) => ({ band: 2, widthMHz, numbers: blocks.get(widthMHz).map(([first]) => first), slots: { [`ghz5NonDfsWidth${widthMHz}`]: false, [`ghz5DfsWidth${widthMHz}`]: true } })),
        { band: 3, widthMHz: 160, numbers: Array.from({ length: 7 }, (_, index) => 5 + index * 32), slots: { ghz6Width160: false } },
    ];
    const supported = Map.groupBy(available, (channel) => channel.band);
    const evaluate = ({ band, widthMHz, numbers, slots }) => {
        const channels = (supported.get(band) ?? []).filter((item) => item.widthMHz === widthMHz);
        const primaries = new Set(channels.map((item) => item.number));
        const nearby = neighbors.get(bands[band].name) ?? [];
        const candidate = (number) => {
            const channel = describe({ band, number, widthMHz });
            const slot = Object.keys(slots).find((key) => slots[key] === channel.dfs);
            return { band, channel, slot, ...interference(nearby.filter(([network]) => overlaps(network.channel, channel))) };
        };
        return numbers.filter((number) => primaries.has(number)).map(candidate);
    };
    const ranked = choices.flatMap(evaluate).sort((a, b) => a.band - b.band || a.rank - b.rank || a.aggregateOverlapRssi - b.aggregateOverlapRssi || a.overlappingCount - b.overlappingCount || a.channel.dfs - b.channel.dfs || b.channel.widthMHz - a.channel.widthMHz || a.channel.number - b.channel.number);
    const candidates = ranked.map(({ rank, channel, overlappingCount, strongestOverlapRssi, aggregateOverlapRssi }) => compact({ channel, overlappingCount, strongestOverlapRssi, aggregateOverlapRssi, severity: severities[rank] }));
    const slots = Map.groupBy(ranked.keys(), (index) => ranked[index].slot);
    const recommendations = Object.fromEntries(slots.entries().map(([slot, [index]]) => [slot, candidates[index]]));
    return { candidates, recommendations: compact(recommendations) };
};

const spectrum = (cells, match, current, available) => {
    const networks = cells.map(({ source, ssid, channel, rssi, noise, beacon }) => {
        const matchesCurrent = source === match?.source;
        const ownNetwork = matchesCurrent || (current.ssid !== undefined && current.ssid === ssid);
        const overlapsCurrent = !ownNetwork && current.channel !== undefined && overlaps(current.channel, channel);
        const coPrimaryCurrent = overlapsCurrent && current.channel.number === channel.number;
        const phyMode = protocols[[7, 6, 5, 4, 3, 1, 2].find((code) => source.supportsPHYMode(code)) ?? 0];
        const security = securities[[12, 11, 14, 9, 4, 7, 2, 6, 1, 0].find((code) => source.supportsSecurity(code))] ?? 'unknown';
        return compact({ ssid, channel, rssi, noise, phyMode, security, matchesCurrent, ownNetwork, overlapsCurrent, coPrimaryCurrent, ...beacon });
    });
    const foreign = networks.filter((network) => !network.ownNetwork).map((network) => [network, 10 ** (network.rssi / 10)]);
    const neighbors = Map.groupBy(foreign, ([network]) => network.channel.band);
    const nearby = (neighbors.get(current.channel?.band) ?? []).filter(([network]) => network.overlapsCurrent);
    const { rank, ...load } = interference(nearby);
    const roamCandidates = networks.filter((network) => network.ownNetwork && !network.matchesCurrent).map(({ channel, rssi, phyMode, channelUtilPct, stationCount, bssColor, roam }) => compact({ channel, rssi, rssiDelta: rssi - current.rssi, phyMode, channelUtilPct, stationCount, bssColor, roam }));
    const coPrimaryCount = nearby.filter(([network]) => network.coPrimaryCurrent).length;
    const bssColorCollisionCount = nearby.filter(([{ bssColor }]) => bssColor !== undefined && bssColor === current.bssColor).length;
    return compact({ ...load, ...alternatives(available, neighbors), scanCount: networks.length, overlapSeverity: severities[rank], coPrimaryCount, bssColorCollisionCount, roamCandidates, networks });
};

// --- [OBSERVATIONS]

const observe = (cell) => {
    const record = ObjC.deepUnwrap(cell.source.scanRecord) ?? {};
    const load = record.QBSS_LOAD_IE;
    const he = record.HE_OP_IE;
    const roam = Object.entries({ k: record.CAPABILITIES & (1 << 12), v: record.EXT_CAPS?.BSS_TRANS_MGMT, r: present(record.MOBILITY_DOMAIN_IE) })
        .filter(([, enabled]) => enabled)
        .map(([name]) => name);
    const neighbors = record.RNR_IE?.NEIGHBOR_AP_INFO_LIST ?? [];
    const rnrChannels = [...new Set(neighbors.map(({ CHANNEL }) => Number(CHANNEL)).filter((number) => number > 0))].sort((a, b) => a - b);
    const features = { roam, rnrChannels, mlo: Boolean(record.MLO_CONNECTION) || present(record.EHT_OP_IE) || present(record.EHT_OP), emlsr: Boolean(record.EMLSR_CONNECTION) };
    const readings = [
        { key: 'channelUtilPct', value: Number(load?.QBSS_CHAN_UTIL), low: 0, high: 255, convert: (v) => Math.round((v * 100) / 255) },
        { key: 'stationCount', value: Number(load?.QBSS_STA_COUNT), low: 0, high: Infinity },
        { key: 'bssColor', value: Number(he?.BSS_COLOR), low: 1, high: 63, disabled: he?.BSS_COLOR_DISABLED },
    ];
    const measured = readings.filter(({ value, low, high, disabled }) => !disabled && low <= value && value <= high);
    const enabled = Object.entries(features).filter(([, value]) => value === true || value.length > 0);
    const beacon = Object.fromEntries([...enabled, ...measured.map(({ key, value, convert = Number }) => [key, convert(value)])]);
    return { ...cell, channel: describe(cell, record.HT_IE?.HT_SECONDARY_CHAN_OFFSET), beacon };
};

const strongest = (cells) => cells.toSorted((a, b) => b.rssi - a.rssi);
const distinct = (cells, direct) => {
    const networks = new Map();
    const bucket = () => new Map();
    const named = cells.filter((cell) => cell.ssid).sort((a, b) => (a === direct) - (b === direct) || Boolean(a.noise) - Boolean(b.noise) || a.rssi - b.rssi);
    return Array.from(new Map(named.values().map((cell) => [networks.getOrInsertComputed(cell.ssid, bucket).getOrInsertComputed(cell.band, bucket).getOrInsertComputed(cell.number, bucket).getOrInsert(cell.widthMHz, cell), cell])).values());
};

const closest = (cells, { ssid, security, phy, rssi }) => {
    const distance = (item) => Math.abs(item.rssi - (rssi ?? item.rssi));
    const compatible = (item) => distance(item) <= 15 && (!securities[security] || item.source.supportsSecurity(security)) && (!phy || item.source.supportsPHYMode(phy));
    const exact = cells.find((item) => present(item.ssid) && item.ssid === ssid);
    const inferred = () =>
        cells
            .filter((item) => !present(ssid) && compatible(item))
            .sort((a, b) => Boolean(b.ssid) - Boolean(a.ssid) || Boolean(b.noise) - Boolean(a.noise) || distance(a) - distance(b))
            .at(0);
    return exact ?? inferred();
};

const scan = (iface, link, { read, scope, order, report }) => {
    const paired = read(iface)
        .map((source) => ({ source, channel: source.wlanChannel }))
        .filter(({ channel }) => !channel.isNil());
    const tuned = paired.map(({ source, channel }) => ({ source, ...fields(channel) }));
    const compatible = (cell) => same(cell, link);
    const cells = (scope?.(tuned, compatible) ?? tuned).map((cell) => ({ ...cell, ssid: cell.source.ssid.js, noise: Number(cell.source.noiseMeasurement) || undefined, rssi: Number(cell.source.rssiValue) }));
    const target = link?.bssid?.toLowerCase();
    const direct = cells.find((cell) => target && compatible(cell) && cell.source.bssid.js?.toLowerCase() === target);
    const selected = order?.(cells, direct) ?? cells;
    const matches = selected.filter(compatible);
    const match = matches.find((cell) => cell === direct) ?? closest(matches, link ?? {});
    return report(selected, match);
};

const survey = (cells, match) => {
    const observations = cells.map(observe);
    return { cells: observations, match: observations[cells.indexOf(match)] };
};

// --- [RADIO]

const reports = (iface, name, policy) => {
    const modes = ['none', 'station', 'ibss', 'hostAP'];
    const hardwareAddress = iface.hardwareAddress.js;
    const available = iface.supportedWLANChannels?.allObjects?.js ?? [];
    const supports6GHz = available.some((channel) => Number(channel.channelBand) === 3);
    const defaults = $.NSUserDefaults.alloc.initWithSuiteName('com.apple.sharingd');
    const store = $.SCDynamicStoreCreate(null, $('wifi.js'), null, null);
    const keys = [name, 'awdl0'].map((target) => ObjC.castRefToObject($.SCDynamicStoreKeyCreateNetworkInterfaceEntity(null, $.kSCDynamicStoreDomainState, $(target), $.kSCEntNetAirPort)));
    const names = keys.map((key) => key.js);
    const interfaces = $(keys);
    return (previous) => {
        const state = ObjC.deepUnwrap(ObjC.castRefToObject($.SCDynamicStoreCopyMultiple(store, interfaces, null))) ?? {};
        const [station, awdl] = names.map((key) => state[key] ?? {});
        const { powerOn } = iface;
        const scanMode = [policy, radio].find((item) => powerOn || !item.requiresPower);
        const [interfaceMode, phy, security] = [iface.interfaceMode, iface.activePHYMode, iface.security].map(Number);
        const ssid = iface.ssid.js;
        const bssid = iface.bssid.js;
        const tuned = iface.wlanChannel;
        const currentChannel = tuned.channelNumber && fields(tuned);
        const associated = powerOn && interfaceMode !== 0 && Boolean(currentChannel);
        const [rssi, noise] = [iface.rssiValue, iface.noiseMeasurement].map((value) => Number(value) || undefined);
        const link = associated && { ...currentChannel, bssid, ssid, phy, security, rssi };
        const identity = [link.band, link.number, link.widthMHz, station.AutoJoinTimestamp?.valueOf(), bssid, ssid, security, phy];
        const prior = previous?.identity.every((value, index) => identity[index] === value) && previous;
        const { match, cells } = prior || scan(iface, link, scanMode);
        const rates = { txRateMbps: Number(iface.transmitRate), nss: Number(iface.numberOfSpatialStreams), maxLinkSpeedMbps: Number(iface.maximumLinkSpeed), apMaxNss: Number(iface.maxNSSSupportedForAP) };
        const metrics = Object.fromEntries(Object.entries(rates).filter(([, value]) => value > 0));
        const origin = [
            { ssid, ssidSource: 'direct' },
            { ssid: match?.ssid, ssidSource: scanMode.source },
        ].find((item) => present(item.ssid));
        const device = { name, hardwareAddress, serviceActive: iface.serviceActive, supports6GHz, countryCode: iface.countryCode.js, mode: modes[interfaceMode] ?? 'unknown', phyMode: protocols[phy] ?? 'unknown', security: securities[security] ?? 'unknown' };
        const connection = { bssid, ssid: origin?.ssid, ssidSource: origin?.ssidSource ?? 'unavailable', ssidRedacted: associated && !present(ssid), channel: match?.channel ?? (currentChannel && describe(currentChannel)) };
        const current = compact({ ...device, ...connection, powerOn, ...(powerOn && { powerSave: iface.powerSaveModeEnabled }), ...(associated && { ...metrics, rssi, noise, snr: rssi - noise, mcsIndex: Number(iface.mcsIndex) }), ...match?.beacon });
        const coexistence = compact({
            airDropMode: defaults.stringForKey('DiscoverableMode').js,
            awdlRealTimeMode: awdl.AWDLRealTimeMode ?? station.AWDLRealTimeMode,
            airPlayActive: station.AirPlay ?? awdl.AirPlay,
            bluetoothAudioInUse: station.BluetoothAudioInUse,
            bluetoothPaging: station['BluetoothPagingInProgress '] ?? station.BluetoothPagingInProgress,
            ccaDesenseUsbPresence: station.SmartCCADesenseUSBPresence,
        });
        return { identity, match, report: { coexistence, current, scanMode: scanMode.mode, spectrum: cells && spectrum(cells, match, current, available.map(fields)) } };
    };
};

// --- [PROCESS]

const fail = (exitCode, message) => {
    throw Object.assign(new Error(message), { exitCode });
};

const write = (stream, text) => stream.writeDataError($(`${text}\n`).dataUsingEncoding($.NSUTF8StringEncoding), null);

const watch = (milliseconds) => (snapshot) => {
    ObjC.bindFunction('kqueue', ['int', []]);
    ObjC.bindFunction('kevent', ['int', ['int', 'void*', 'int', 'void*', 'int', 'void*']]);
    const signals = [Number($.SIGINT), Number($.SIGTERM)];
    const bytes = (words) => $(String.fromCharCode(...new Uint8Array(BigInt64Array.from(words).buffer))).dataUsingEncoding($.NSISOLatin1StringEncoding);
    const addSignal = (1n << 16n) | BigInt.asUintN(16, -6n);
    const changes = bytes(signals.flatMap((signal) => [BigInt(signal), addSignal, 0n, 0n]));
    const timeout = bytes([BigInt(Math.floor(milliseconds / 1000)), BigInt((milliseconds % 1000) * 1_000_000)]);
    const received = $.NSMutableData.dataWithLength(Number(changes.length) / signals.length);
    const output = $.NSFileHandle.fileHandleWithStandardOutput;
    signals.forEach((signal) => {
        $.signal(signal, 1);
    });
    const queue = Number($.kqueue());
    const requireEvent = (result, message) => Number(result) >= 0 || fail(1, message);
    const wait = () => {
        const count = $.kevent(queue, null, 0, received.mutableBytes, 1, timeout.bytes);
        requireEvent(count, 'cannot wait for Wi-Fi watch signals');
        return { done: count > 0 };
    };
    requireEvent(queue, 'cannot create Wi-Fi watch queue');
    try {
        const initial = requireEvent($.kevent(queue, changes.bytes, signals.length, null, 0, null), 'cannot register Wi-Fi watch signals');
        const ticks = Iterator.concat([initial], Iterator.from({ next: wait }));
        return ticks.reduce((previous) => {
            const frame = snapshot(previous);
            return (write(output, JSON.stringify(frame.report)) && frame) || $.exit(0);
        }, undefined);
    } finally {
        $.close(queue);
    }
};

const options = (argv) => {
    const args = argv.values();
    const value = (flag) => args.next().value?.match(/^(?!-).*$/sv)?.[0] ?? fail(2, `missing value for ${flag}`);
    const stream = (flag) => {
        const raw = value(flag);
        const ms = Number(raw);
        return { policy: radio, run: watch((Number.isInteger(ms) && ms > 0 && ms) || fail(2, `invalid value for ${flag}: ${raw}`)) };
    };
    const help = () => {
        write(
            $.NSFileHandle.fileHandleWithStandardOutput,
            'Usage: wifi.js [--no-scan | --cached | --watch <ms>] [-i|--interface <name>] [-h|--help]\n  --no-scan | --cached  Radio/coexistence or cached spectrum (default: active)\n  -w, --watch MS        Stream compact NDJSON snapshots every MS ms\n  -i, --interface NAME  Wi-Fi interface name (default: primary)',
        );
        $.exit(0);
    };
    const named = (flag, settings) => ({ ...settings, name: value(flag) });
    const select =
        (read) =>
        (flag, { selected = flag, name, run }) => ({ selected: (selected === flag && flag) || fail(2, `conflicting options ${selected} ${flag}`), name, run, ...read(flag) });
    const flags = new Map([
        ['--cached', select(() => ({ policy: cache }))],
        ['--no-scan', select(() => ({ policy: radio }))],
        ['-i', named],
        ['--interface', named],
        ['-w', select(stream)],
        ['--watch', select(stream)],
        ['-h', help],
        ['--help', help],
    ]);
    return args.reduce((settings, flag) => (flags.get(flag) ?? fail(2, `unknown option ${flag}`))(flag, settings), { policy: active, run: (snapshot) => write($.NSFileHandle.fileHandleWithStandardOutput, JSON.stringify(snapshot().report, null, 2)) });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const cached = (iface) => iface.cachedScanResults?.allObjects?.js ?? [];

const radio = { mode: 'none', source: 'cacheMatch', read: cached, scope: (cells, compatible) => cells.filter(compatible), report: (_, match) => ({ match: match && observe(match) }) };
const cache = { mode: 'cached', source: radio.source, read: cached, requiresPower: true, order: (cells, direct) => strongest(distinct(cells, direct)), report: survey };
const active = {
    ...cache,
    mode: 'active',
    source: 'scanMatch',
    order: strongest,
    read: (iface) => {
        const error = $();
        const result = iface.scanForNetworksWithNameError($(), error);
        return result?.allObjects?.js ?? fail(1, `${iface.interfaceName.js}: scan failed: ${error.localizedDescription?.js ?? 'scan failed'}`);
    },
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

globalThis.run = (argv) => {
    $.signal(Number($.SIGPIPE), 1);
    try {
        const { name, policy, run } = options(argv);
        const reason = (name && `${name}: interface not found`) || 'no Wi-Fi interface';
        const client = $.CWWiFiClient.sharedWiFiClient;
        const iface = client.interfaceWithName($(name));
        const selected = iface.interfaceName?.js ?? fail(1, `${reason} (available: ${(ObjC.deepUnwrap(client.interfaceNames) ?? []).join(', ')})`);
        run(reports(iface, selected, policy));
        $.exit(0);
    } catch (error) {
        write($.NSFileHandle.fileHandleWithStandardError, `error: ${error?.message ?? JSON.stringify(error)}`);
        $.exit(error?.exitCode ?? 1);
    }
};
