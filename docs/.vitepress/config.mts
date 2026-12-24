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
      { text: '文档', link: '/guide/getting-started' },
      {
        text: '工具',
        items: [
          { text: '一键刷机', link: '/flash' },
          { text: '蓝牙配网', link: '/setup' }
        ]
      }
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
