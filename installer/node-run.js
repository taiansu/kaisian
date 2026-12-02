// Linux/WSL adapter. The shared planner is embedded before this file.
function runNode(argv) {
  const fs = require('fs');
  const path = require('path');
  const childProcess = require('child_process');
  const [manifestPath, checkout, sandbox, , , , tty, fzf] = argv;
  const canceled = {};

  function readText(filename) {
    try {
      return fs.readFileSync(filename, 'utf8');
    } catch (error) {
      fail('invalid_manifest', 'file_not_found', filename);
    }
  }
  function writeText(name, text) {
    fs.writeFileSync(path.join(sandbox, name), text, 'utf8');
  }

  const io = {
    readText,
    writeText,
    isPackageDirectory(name) {
      try {
        return fs.lstatSync(path.join(checkout, name)).isDirectory();
      } catch (error) {
        return false;
      }
    },
    isCheckoutFile(name) {
      try {
        return fs.statSync(path.join(checkout, name)).isFile();
      } catch (error) {
        return false;
      }
    },
    choose(candidates) {
      const inputPath = path.join(sandbox, 'fzf_candidates.txt');
      const outputPath = path.join(sandbox, 'fzf_output.txt');
      writeText('fzf_candidates.txt', candidates.join('\n') + '\n');
      writeText('fzf_output.txt', '');

      let input;
      let output;
      const onInterrupt = () => {};
      process.on('SIGINT', onInterrupt);
      try {
        input = fs.openSync(inputPath, 'r');
        output = fs.openSync(outputPath, 'w');
        const result = childProcess.spawnSync(fzf, ['--multi', '--with-nth=1,2'], {
          stdio: [input, output, 'inherit']
        });
        if (result.error) fail('fzf_failed', 127);
        if (result.status === 130 || result.signal === 'SIGINT') throw canceled;
        if (result.status !== 0) fail('fzf_failed', result.status === null ? 127 : result.status);
      } finally {
        process.removeListener('SIGINT', onInterrupt);
        if (input !== undefined) fs.closeSync(input);
        if (output !== undefined) fs.closeSync(output);
      }

      let text;
      try {
        text = fs.readFileSync(outputPath, 'utf8');
      } catch (error) {
        fail('fzf_failed', 'invalid output');
      }
      if (typeof text !== 'string') fail('fzf_failed', 'invalid output');
      if (text === '') return [];
      const lines = text.split('\n');
      if (lines[lines.length - 1] === '') lines.pop();
      return lines;
    }
  };

  return runPlanner(argv, io, canceled);
}

// `node --input-type=commonjs - < eight planner arguments` reads this bundle from stdin.
if (typeof process !== 'undefined' && process.argv[1] === '-') {
  process.stdout.write(runNode(process.argv.slice(2)));
}
