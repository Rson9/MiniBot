import { defineConfig } from 'vitepress'

export default defineConfig({
  title: 'MiniBot',
  cleanUrls: true,
  head: [
    ['link', { rel: 'icon', type: 'image/svg+xml', href: '/favicon.svg' }]
  ],
  vue: {
    template: {
      compilerOptions: {
        isCustomElement: (tag) => tag.startsWith('esp-web-')
      }
    }
  },
  themeConfig: {
    logo: { light: '/logo.svg', dark: '/logo-dark.svg' },
    siteTitle: 'MiniBot',
    socialLinks: [
      { icon: 'github', link: 'https://github.com/Rson9/MiniBot' }
    ],
    search: {
      provider: 'local',
      options: {
        locales: {
          root: {
            translations: {
              button: { buttonText: '搜索文档...' },
              modal: {
                noResultsText: '未找到相关内容',
                resetButtonTitle: '清除查询',
                footer: { selectText: '选择', navigateText: '切换', closeText: '关闭' }
              }
            }
          }
        }
      }
    }
  },
  locales: {
    root: {
      label: '简体中文',
      lang: 'zh-CN',
      description: '纯 Zig ESP32-S3 AI 语音桌宠',
      themeConfig: {
        nav: [
          { text: '文档', link: '/guide/getting-started' }
        ],
        sidebar: [
          {
            text: '入门',
            items: [
              { text: '快速上手', link: '/guide/getting-started' },
              { text: '硬件接线', link: '/guide/hardware' }
            ]
          },
          {
            text: '设计',
            items: [
              { text: '技术架构', link: '/guide/architecture' },
              { text: 'BLE 与语音协议', link: '/guide/protocol' },
              { text: '安全设计', link: '/guide/security' }
            ]
          },
          {
            text: '社区',
            items: [
              { text: '贡献指南', link: '/guide/contributing' }
            ]
          },
          {
            text: '工具',
            items: [
              { text: '一键刷机', link: '/flash' },
              { text: '蓝牙配网', link: '/setup' }
            ]
          }
        ],
        outline: { label: '本页目录' },
        docFooter: { prev: '上一页', next: '下一页' },
        footer: {
          message: '基于 Apache-2.0 协议开源 · Pure Zig on ESP32-S3',
          copyright: 'Copyright © 2026 MiniBot'
        }
      }
    },
    en: {
      label: 'English',
      lang: 'en-US',
      link: '/en/',
      description: 'Pure-Zig ESP32-S3 AI Voice Desktop Pet',
      themeConfig: {
        nav: [
          { text: 'Docs', link: '/en/guide/getting-started' }
        ],
        sidebar: [
          {
            text: 'Getting Started',
            items: [
              { text: 'Quick Start', link: '/en/guide/getting-started' },
              { text: 'Hardware & Wiring', link: '/en/guide/hardware' }
            ]
          },
          {
            text: 'Design',
            items: [
              { text: 'Architecture', link: '/en/guide/architecture' },
              { text: 'BLE & Voice Protocols', link: '/en/guide/protocol' },
              { text: 'Security', link: '/en/guide/security' }
            ]
          },
          {
            text: 'Community',
            items: [
              { text: 'Contributing', link: '/en/guide/contributing' }
            ]
          },
          {
            text: 'Tools',
            items: [
              { text: 'Web Flasher', link: '/en/flash' },
              { text: 'BLE Setup', link: '/en/setup' }
            ]
          }
        ],
        outline: { label: 'On this page' },
        docFooter: { prev: 'Previous', next: 'Next' },
        footer: {
          message: 'Released under the Apache-2.0 License · Pure Zig on ESP32-S3',
          copyright: 'Copyright © 2026 MiniBot'
        }
      }
    }
  }
})
