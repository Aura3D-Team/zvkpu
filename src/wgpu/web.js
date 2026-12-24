// What a page does for zvkpu.wgpu, next to emdawnwebgpu's own library: opens the GPU before `main` runs, since nothing
// can wait for it afterwards. Linked with `emcc --js-library`.
addToLibrary({
  $zvkpuDevice: { device: null, isLost: false },
  $zvkpuDevice__deps: ['$addRunDependency', '$removeRunDependency', '$addOnPreRun'],
  $zvkpuDevice__postset: 'addOnPreRun(() => { addRunDependency("zvkpu"); zvkpuOpen().finally(() => removeRunDependency("zvkpu")); });',

  $zvkpuOpen__deps: ['$zvkpuDevice'],
  $zvkpuOpen: async () => {
    try {
      const adapter = await navigator.gpu?.requestAdapter({ powerPreference: 'high-performance' });
      if (!adapter) return console.warn('zvkpu: this browser offers no WebGPU');
      // The defaults are what the weakest GPU has: ask for all of this one.
      const requiredLimits = {};
      for (const name in adapter.limits) requiredLimits[name] = adapter.limits[name];
      const device = await adapter.requestDevice({ requiredFeatures: [...adapter.features], requiredLimits });
      device.addEventListener('uncapturederror', ({ error }) => console.error(`zvkpu: ${error.message}`));
      device.lost.then(({ reason, message }) => {
        if (reason === 'destroyed') return; // by the app, at its end
        console.error(`zvkpu: device lost: ${message}`);
        zvkpuDevice.isLost = true;
      });
      zvkpuDevice.device = device;
    } catch (error) {
      console.error(`zvkpu: no device: ${error.message}`);
    }
  },

  // The WGPUDevice, or null when there is none.
  zvkpu_web_device__deps: ['$zvkpuDevice', '$zvkpuOpen', '$WebGPU'],
  zvkpu_web_device: (instance) => (zvkpuDevice.device ? WebGPU.importJsDevice(zvkpuDevice.device, instance) : 0),

  zvkpu_web_is_lost__deps: ['$zvkpuDevice'],
  zvkpu_web_is_lost: () => zvkpuDevice.isLost,
});
