// Collects chains/crowdfunds/<chainId>/RealityETH_Crowdfund.json into generated/crowdfunds.json,
// keyed by chain ID. RealityETH_Crowdfund is one contract per chain that works with every
// RealityETH contract on it, so it lives outside chains/deployments/<chainId>/<token>/.

'use strict';

const fs   = require('fs');
const path = require('path');

const base = path.resolve(__dirname, '..');
const dir  = path.join(base, 'chains/crowdfunds');

const crowdfunds = {};
if (fs.existsSync(dir)) {
  for (const chainId of fs.readdirSync(dir).sort((a, b) => Number(a) - Number(b))) {
    const file = path.join(dir, chainId, 'RealityETH_Crowdfund.json');
    if (fs.existsSync(file)) crowdfunds[chainId] = JSON.parse(fs.readFileSync(file, 'utf8'));
  }
}

fs.writeFileSync(path.join(base, 'generated/crowdfunds.json'), JSON.stringify(crowdfunds, null, 4) + '\n');
