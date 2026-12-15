import { AccountToken, DnsRecord, getAccountApiTokenPermissionGroupsListOutput, getZoneOutput, ZoneDnssec, ZoneSetting } from '@pulumi/cloudflare';
import { jsonStringify } from '@pulumi/pulumi';
import { Record, Schema } from 'effect';
import type { Inventory } from '#/inventory';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ZONE_SCOPE = 'com.cloudflare.api.account.zone';

// --- [MODELS] --------------------------------------------------------------------------

const decodePermissionGroup = Schema.decodeUnknownPromise(Schema.Struct({ id: Schema.NonEmptyString }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const configureZone = ({ domain, hosts, cloudflare: { accountId } }: Pick<Inventory, 'domain' | 'hosts' | 'cloudflare'>) => {
    const { zoneId } = getZoneOutput({ filter: { name: domain } });
    const permissionGroups = getAccountApiTokenPermissionGroupsListOutput({ accountId, scope: ZONE_SCOPE }).results;
    return {
        zoneId,
        dnssec: new ZoneDnssec(domain, { zoneId, status: 'active' }),
        http3: new ZoneSetting(`${domain}-http3`, { zoneId, settingId: 'http3', value: 'on' }),
        records: Record.collect(hosts, (label, { records, cnames }) => {
            const host = `${label}.${domain}`;
            return [
                ...Record.toEntries(records).flatMap(([type, contents]) => contents.map((content) => ({ key: `${host}/${content}`, name: host, type, content }))),
                ...cnames.map((name) => ({ key: name, name, type: 'CNAME', content: host })),
                ...(cnames.length === 0 ? [] : [{ key: `${host}/HTTPS`, name: host, type: 'HTTPS', data: { priority: 1, target: '.', value: 'alpn="h3,h2"' } }]),
            ].map(({ key, ...record }, index) => new DnsRecord(key, { zoneId, ttl: 1, proxied: false, ...record }, { aliases: index === 0 ? [{ name: host }] : [] }));
        }),
        dnsToken: new AccountToken(`${domain}-dns`, {
            accountId,
            name: `${domain} DNS edit`,
            policies: [{ effect: 'allow', permissionGroups: ['DNS Write', 'Zone Read'].map((groupName) => permissionGroups.apply((available) => decodePermissionGroup(available.find(({ name }) => name === groupName)))), resources: jsonStringify(zoneId.apply((id) => ({ [`${ZONE_SCOPE}.${id}`]: '*' }))) }],
        }),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { configureZone };
