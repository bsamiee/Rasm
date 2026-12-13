import { AccountToken, DnsRecord, getAccountApiTokenPermissionGroupsListOutput, getZoneOutput, ZoneDnssec } from '@pulumi/cloudflare';
import { jsonStringify } from '@pulumi/pulumi';
import { Record, Schema } from 'effect';
import type { Fleet } from '#/fleet';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SCOPE = 'com.cloudflare.api.account.zone';

// --- [MODELS] --------------------------------------------------------------------------

const decodeGroup = Schema.decodeUnknownPromise(Schema.Struct({ id: Schema.NonEmptyString }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Zone = ({ domain, hosts, cloudflare: { accountId } }: Pick<Fleet, 'domain' | 'hosts' | 'cloudflare'>) => {
    const { zoneId } = getZoneOutput({ filter: { name: domain } });
    const groups = getAccountApiTokenPermissionGroupsListOutput({ accountId, scope: SCOPE }).results;
    return {
        zoneId,
        dnssec: new ZoneDnssec(domain, { zoneId, status: 'active' }),
        records: Record.collect(hosts, (label, { records, cnames }) => {
            const host = `${label}.${domain}`;
            return [
                ...Record.toEntries(records).flatMap(([type, contents]) => contents.map((content) => ({ key: `${host}/${content}`, name: host, type, content }))),
                ...cnames.map((name) => ({ key: name, name, type: 'CNAME', content: host })),
                ...(cnames.length === 0 ? [] : [{ key: `${host}/HTTPS`, name: host, type: 'HTTPS', data: { priority: 1, target: '.', value: 'alpn="h3,h2"' } }]),
            ].map(({ key, ...row }, index) => new DnsRecord(key, { zoneId, ttl: 1, proxied: false, ...row }, { aliases: index === 0 ? [{ name: host }] : [] }));
        }),
        acme: new AccountToken(`${domain}-dns`, {
            accountId,
            name: `${domain} DNS edit`,
            policies: [
                {
                    effect: 'allow',
                    permissionGroups: ['DNS Write', 'Zone Read'].map((wanted) => groups.apply((held) => decodeGroup(held.find(({ name }) => name === wanted)))),
                    resources: jsonStringify(zoneId.apply((id) => ({ [`${SCOPE}.${id}`]: '*' }))),
                },
            ],
        }),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Zone };
