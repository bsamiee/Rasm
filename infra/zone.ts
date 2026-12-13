import { AccountToken, DnsRecord, getAccountApiTokenPermissionGroupsListOutput, getZeroTrustOrganizationOutput, getZoneOutput, ZeroTrustAccessIdentityProvider, ZeroTrustOrganization, ZoneDnssec } from '@pulumi/cloudflare';
import { interpolate, jsonStringify } from '@pulumi/pulumi';
import { Record, Schema } from 'effect';
import type { Fleet } from '#/fleet';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ZONE_SCOPE = 'com.cloudflare.api.account.zone';
const ACME_PERMISSIONS: ReadonlySet<string> = new Set(['DNS Write', 'Zone Read']);

// --- [MODELS] --------------------------------------------------------------------------

const Group = Schema.Struct({ id: Schema.NonEmptyString });
const decodeGroups = Schema.decodeUnknownPromise(Schema.mutable(Schema.Array(Group).check(Schema.isMinLength(ACME_PERMISSIONS.size))));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Zone = ({ domain, hosts, cloudflare: { accountId } }: Pick<Fleet, 'domain' | 'hosts' | 'cloudflare'>) => {
    const { zoneId } = getZoneOutput({ filter: { name: domain } });
    const organization = getZeroTrustOrganizationOutput({ accountId });
    const { value: token } = new AccountToken(`${domain}-dns`, {
        accountId,
        name: `${domain} DNS edit`,
        policies: [
            {
                effect: 'allow',
                permissionGroups: getAccountApiTokenPermissionGroupsListOutput({ accountId, scope: ZONE_SCOPE }).results.apply((groups) => decodeGroups(groups.filter(({ name }) => ACME_PERMISSIONS.has(name)))),
                resources: jsonStringify(zoneId.apply((id) => ({ [`${ZONE_SCOPE}.${id}`]: '*' }))),
            },
        ],
    });
    return {
        hosts: Record.mapEntries(hosts, ({ records, cnames }, label) => {
            const host = `${label}.${domain}`;
            return [
                host,
                {
                    addresses: Record.toEntries(records).flatMap(([type, contents]) => contents.map((content, index) => new DnsRecord(`${host}/${content}`, { zoneId, name: host, type, content, ttl: 1, proxied: false }, { aliases: type === 'A' && index === 0 ? [{ name: host }] : [] }).content)),
                    cnames: cnames.map((cname) => new DnsRecord(cname, { zoneId, name: cname, type: 'CNAME', content: host, ttl: 1, proxied: false }).name),
                },
            ];
        }),
        dnssec: new ZoneDnssec(domain, { zoneId, status: 'active' }).status,
        access: new ZeroTrustOrganization('access', { accountId, name: organization.name, authDomain: organization.authDomain, strictServiceTokenAuth: true }, { protect: true, aliases: [{ name: organization.name }] }).authDomain,
        identityProvider: new ZeroTrustAccessIdentityProvider('onetimepin', { accountId, name: 'One-time PIN', type: 'onetimepin', config: {} }, { protect: true, aliases: [{ name: interpolate`${organization.name}-onetimepin` }] }).id,
        token,
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Zone };
