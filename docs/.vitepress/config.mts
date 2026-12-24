import { defineConfig } from 'vitepress'

export default defineConfig({
  lang: 'zh-CN',
  title: 'MiniBot',
  description: '100% 纯 Zig ESP32-S3 AI 语音桌宠 — 零 LwIP / 零 mbedTLS / 零 NVS',
  cleanUrls: true,
  vue: {
    template: {
      compilerOptions: {
        isCustomElement: (tag) => tag.startsWith('esp-web-')
      }
    }
  },
  themeConfig: {
    siteTitle: 'MiniBot',
    nav: [
      { text: '快速上手', link: '/guide/getting-started' },
      { text: '硬件接线', link: '/guide/hardware' },
      { text: '技术架构', link: '/guide/architecture' },
      { text: '协议与安全', link: '/guide/protocol' },
      { text: '贡献指南', link: '/guide/contributing' },
      { text: '一键刷机', link: '/flash' },
      { text: '蓝牙配网', link: '/setup.html', target: '_self' }
    ],
    sidebar: [
      {
        text: '入门指南',
        items: [
          { text: '快速上手', link: '/guide/getting-started' },
          { text: '硬件物料与接线', link: '/guide/hardware' },
          { text: '浏览器一键刷机', link: '/flash' },
          { text: '浏览器蓝牙配网', link: '/setup.html', target: '_self' }
        ]
      },
      {
        text: '核心设计',
        items: [
          { text: '纯 Zig 技术架构', link: '/guide/architecture' },
          { text: 'BLE 与语音协议', link: '/guide/protocol' },
          { text: '安全防线设计', link: '/guide/security' }
        ]
      },
      {
        text: '开源社区',
        items: [
          { text: '贡献指南与规范', link: '/guide/contributing' }
        ]
      }
    ],
    socialLinks: [
      { icon: 'github', link: 'https://github.com/Rson9/MiniBot' }
    ],
    search: {
      provider: 'local'
    },
    outline: {
      label: '本页目录'
    },
    docFooter: {
      prev: '上一页',
      next: '下一页'
    },
    footer: {
      message: '基于 Apache-2.0 协议开源 · 100% Pure Zig on ESP32-S3',
      copyright: 'Copyright © 2026 MiniBot'
    }
  }
})
