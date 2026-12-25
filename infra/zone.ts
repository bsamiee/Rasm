import { DnsRecord, getZoneOutput, ZoneDnssec, ZoneSetting } from '@pulumi/cloudflare';
import { createAccountToken } from '@rasm/web-hosting/deploy/create-account-token.node';
import { Record } from 'effect';
import type { Inventory } from '#/inventory';

// --- [COMPOSITION] ---------------------------------------------------------------------

const configureZone = ({ domain, hosts, publicServices, cloudflare: { accountId } }: Pick<Inventory, 'domain' | 'hosts' | 'publicServices' | 'cloudflare'>) => {
    const { zoneId } = getZoneOutput({ filter: { name: domain } });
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
        dnsToken: createAccountToken(`${domain}-dns`, { accountId, title: `${domain} DNS edit`, scope: 'com.cloudflare.api.account.zone', permissions: ['DNS Write', 'Zone Read'], resources: [zoneId] }),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { configureZone };
