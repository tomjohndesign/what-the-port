import Landing from './components/Landing'
import { JsonLd } from './components/JsonLd'
import { softwareApplication, website } from '@/lib/structured-data'

export default function Home() {
  return (
    <>
      <link rel="preload" href="/scenes/house.jpg" as="image" media="(min-width: 900px) and (min-aspect-ratio: 1/1)" />
      <link rel="preload" href="/scenes/laptop.jpg" as="image" media="(min-width: 900px) and (min-aspect-ratio: 1/1)" />
      <JsonLd data={[softwareApplication(), website()]} />
      <Landing />
    </>
  )
}
