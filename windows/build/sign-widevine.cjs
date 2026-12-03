const { execFileSync } = require('node:child_process');

module.exports = ({ appOutDir, electronPlatformName }) => {
  if (electronPlatformName !== 'win32' || process.env.STREAMY_EVS_SIGN !== '1') return;
  execFileSync('python', ['-m', 'castlabs_evs.vmp', '--no-ask', 'sign-pkg', appOutDir], { stdio: 'inherit' });
  execFileSync('python', ['-m', 'castlabs_evs.vmp', '--no-ask', 'verify-pkg', appOutDir], { stdio: 'inherit' });
};
