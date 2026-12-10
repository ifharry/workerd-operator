import { defineConfig } from 'vitepress'

export default defineConfig({
  title: 'workerd-operator',
  description: 'Self-hosted Cloudflare Workers platform on Kubernetes powered by cloudflare/workerd, Erlang/OTP RPC, Wrangler v4, and Multi-POP Anycast.',
  base: '/workerd-operator/',
  lang: 'en-US',
  cleanUrls: true,
  lastUpdated: true,

  head: [
    ['link', { rel: 'icon', type: 'image/svg+xml', href: '/workerd-operator/favicon.svg' }],
    ['meta', { name: 'theme-color', content: '#F6821F' }],
    ['meta', { property: 'og:type', content: 'website' }],
    ['meta', { property: 'og:title', content: 'workerd-operator' }],
    ['meta', { property: 'og:description', content: 'Run Cloudflare Workers (cloudflare/workerd) on Kubernetes with Wrangler v4, all 26 official bindings, custom bindings, gRPC-Web, and Multi-POP Anycast.' }],
  ],

  themeConfig: {
    logo: '/logo.svg',
    siteTitle: 'workerd-operator',

    search: {
      provider: 'local',
      options: {
        detailedView: true,
      },
    },

    nav: [
      { text: 'Guide', link: '/guide/getting-started', activeMatch: '^/guide/' },
      { text: 'Configuration', link: '/config/helm', activeMatch: '^/config/' },
      { text: 'Bindings (26)', link: '/bindings/', activeMatch: '^/bindings/' },
      { text: 'Multi-POP', link: '/operations/multi-pop', activeMatch: '^/operations/' },
      { text: 'Reference', link: '/reference/architecture', activeMatch: '^/reference/' },
    ],

    sidebar: [
      {
        text: 'Guide',
        collapsed: false,
        items: [
          { text: 'Getting Started', link: '/guide/getting-started' },
          { text: 'Deploy Your First Worker', link: '/guide/first-worker' },
          { text: 'Wrangler v4 CLI Reference', link: '/guide/wrangler' },
          { text: 'Web UI Dashboard', link: '/guide/web-ui' },
        ],
      },
      {
        text: 'Configuration',
        collapsed: false,
        items: [
          { text: 'Helm Chart Values', link: '/config/helm' },
          { text: 'Kubernetes CRDs', link: '/config/crds' },
          { text: 'Storage Backends', link: '/config/storage' },
          { text: 'Routing & Isolate Scaling', link: '/config/routing-scaling' },
          { text: 'Authentication & SSO', link: '/config/auth' },
          { text: 'White-Label Branding', link: '/config/branding' },
          { text: 'Environment Variables', link: '/config/env-vars' },
        ],
      },
      {
        text: 'Bindings',
        collapsed: false,
        items: [
          { text: 'All 26 Official Bindings', link: '/bindings/' },
          { text: 'Core Native Bindings', link: '/bindings/core' },
          { text: 'Downstream-Backed Bindings', link: '/bindings/downstream' },
          { text: 'Platform Runtime Bindings', link: '/bindings/platform' },
          { text: 'Custom Bindings (CRD)', link: '/bindings/custom' },
        ],
      },
      {
        text: 'Multi-POP & Operations',
        collapsed: false,
        items: [
          { text: 'Multi-POP & Leader Election', link: '/operations/multi-pop' },
          { text: 'Global Anycast Routing', link: '/operations/anycast' },
          { text: 'Dual-Region Azure AKS', link: '/operations/azure-aks' },
        ],
      },
      {
        text: 'Reference',
        collapsed: false,
        items: [
          { text: 'System Architecture', link: '/reference/architecture' },
          { text: 'gRPC-Web Management API', link: '/reference/grpc-web' },
          { text: 'Erlang RPC Wire Protocol', link: '/reference/protocol' },
        ],
      },
    ],

    editLink: {
      pattern: 'https://github.com/ifharry/workerd-operator/edit/main/website/:path',
      text: 'Edit this page on GitHub',
    },

    socialLinks: [
      { icon: 'github', link: 'https://github.com/ifharry/workerd-operator' },
    ],

    footer: {
      message: 'Self-hosted Cloudflare Workers platform for Kubernetes.',
      copyright: 'workerd-operator · Built with VitePress',
    },

    outline: {
      level: [2, 3],
    },
  },
})
