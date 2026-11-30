import { build } from "esbuild";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

// Preserve real JSX, hooks, translations and SingZ markup; retain the actual
// Button callbacks before SSR discards DOM event handlers.
export async function migrationRenderer() {
    const directory = await mkdtemp(join(tmpdir(), "loopz-action-matrix-"));
    const ui = new URL(
        "../node_modules/@singz/ui/dist/index.js",
        import.meta.url,
    ).pathname;
    const file = join(directory, "render.mjs");
    await build({
        stdin: {
            loader: "jsx",
            resolveDir: new URL("..", import.meta.url).pathname,
            contents: `import React from 'react'; import {renderToStaticMarkup} from 'react-dom/server';
import {MigrationPanel, MigrationBanners} from './src/Migration.jsx';
import {setLanguage} from './src/i18n.js';
export function render(state, transport, language='en') {
setLanguage(language); globalThis.__migrationButtons=[];
const props={state,transport,refresh(){},onShowLogs(){}};
const html=renderToStaticMarkup(React.createElement(React.Fragment,null,React.createElement(MigrationPanel,props),React.createElement(MigrationBanners,props)));
return {html,buttons:globalThis.__migrationButtons}; }`,
        },
        plugins: [
            {
                name: "retain-real-button-handlers",
                setup(api) {
                    api.onResolve({ filter: /^@singz\/ui$/ }, () => ({
                        path: "ui",
                        namespace: "capture",
                    }));
                    api.onLoad({ filter: /.*/, namespace: "capture" }, () => ({
                        loader: "jsx",
                        resolveDir: new URL("..", import.meta.url).pathname,
                        contents: `import React from 'react'; export * from ${JSON.stringify(ui)};
import {Button as RealButton, LinkButton as RealLinkButton} from ${JSON.stringify(ui)};
export function Button(props){globalThis.__migrationButtons.push(props);return React.createElement(RealButton,props);}
export function LinkButton(props){globalThis.__migrationButtons.push(props);return React.createElement(RealLinkButton,props);}`,
                    }));
                },
            },
        ],
        bundle: true,
        platform: "node",
        format: "esm",
        outfile: file,
        banner: {
            js: "import {createRequire} from 'node:module'; const require=createRequire(import.meta.url);",
        },
    });
    const renderer = await import(pathToFileURL(file));
    return {
        ...renderer,
        close: () => rm(directory, { recursive: true, force: true }),
    };
}
