import { AccountToken, DnsRecord, getAccountApiTokenPermissionGroupsListOutput, getZoneOutput, ZoneDnssec, ZoneSetting } from '@pulumi/cloudflare';
import { jsonStringify } from '@pulumi/pulumi';
import { Record, Schema } from 'effect';
import type { Inventory } from '#/inventory';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ZONE_SCOPE = 'com.cloudflare.api.account.zone';

// --- [MODELS] --------------------------------------------------------------------------

const decodePermissionGroup = Schema.decodeUnknownPromise(Schema.Struct({ id: Schema.NonEmptyString }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const configureZone = ({ domain, hosts, publicServices, cloudflare: { accountId } }: Pick<Inventory, 'domain' | 'hosts' | 'publicServices' | 'cloudflare'>) => {
    const { zoneId } = getZoneOutput({ filter: { name: domain } });
    const permissionGroups = getAccountApiTokenPermissionGroupsListOutput({ accountId, scope: ZONE_SCOPE }).results;
    return {
        zoneId,
        dnssec: new ZoneDnssec(domain, { zoneId, status: 'active' }),
        http3: new ZoneSetting(`${domain}-http3`, { zoneId, settingId: 'http3', value: 'on' }),
        services: Record.collect(publicServices, (name, { target, proxied }) => new DnsRecord(name, { zoneId, name, content: target, type: 'CNAME', ttl: 1, proxied })),
        records: Record.collect(hosts, (label, { records, ingress }) => {
            const host = `${label}.${domain}`;
            const common = { zoneId, name: host, ttl: 1, proxied: false };
            return [
                ...Record.toEntries(records).flatMap(([type, contents]) => contents.map((content) => new DnsRecord(`${host}/${content}`, { ...common, type, content }))),
                ...(ingress === null ? [] : [new DnsRecord(`${host}/HTTPS`, { ...common, type: 'HTTPS', data: { priority: 1, target: '.', value: `alpn="${ingress.alpn.join(',')}"${ingress.port === 443 ? '' : ` port=${ingress.port}`}` } })]),
            ];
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
