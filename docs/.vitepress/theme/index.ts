import DefaultTheme from 'vitepress/theme'
import ArchDiagram from './components/ArchDiagram.vue'
import WiringDiagram from './components/WiringDiagram.vue'
import FlowDiagram from './components/FlowDiagram.vue'
import './custom.css'

export default {
  extends: DefaultTheme,
  enhanceApp({ app }) {
    app.component('ArchDiagram', ArchDiagram)
    app.component('WiringDiagram', WiringDiagram)
    app.component('FlowDiagram', FlowDiagram)
  }
}
