export const startCapture: () => number;
export const stopCapture: () => void;
export const registerOnCaptureStarted: (cb: () => void) => void;
export const registerOnLanguage: (cb: (lang: number) => void) => void;
