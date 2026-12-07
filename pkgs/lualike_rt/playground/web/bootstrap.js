import { compileStreaming } from '../build/main.mjs';

try {
  const app = await compileStreaming(fetch('../build/main.wasm'));
  const instance = await app.instantiate({});
  instance.invokeMain();
} catch (error) {
  console.error('Unable to start the Dart Wasm playground', error);
  document.body.dataset.dartError = String(error?.stack ?? error);
}
