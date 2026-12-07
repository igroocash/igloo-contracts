import { execFileSync } from 'node:child_process'
import { closeSync, constants, fstatSync, openSync, readSync } from 'node:fs'
import { join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

const root = fileURLToPath(new URL('../', import.meta.url))
const vendor = 'vendor/fireblocks-evm-ml-dsa-verifier'
const vendorSourceUnit = '.private/vendor/evm-ml-dsa-verifier/src'
const compilerVersion = '0.8.30+commit.73712a01'
const coreWriter = '0x3333333333333333333333333333333333333333'
const nativeUsdc = '0xb88339CB7199b77E23DB6E890353E22632Ba630f'
const maximumRuntimeBytes = 24_576
const maxManifestBytes = 256 * 1024
const maxSourceBytes = 256 * 1024
const maxCompilerBytes = 2 * 1024 * 1024
const durationMs = 60_000

const verifierSource = `${vendorSourceUnit}/MLDSA44Verifier.sol`
const publisherSource = 'contracts/KeyBlobPublisher.sol'
const factorySource = 'contracts/AccountFactory.sol'
const accountSource = 'contracts/PostQuantumAccount.sol'
const verifierDependencies = ['Decode', 'FastKeccak170', 'IMLDSAVerifier', 'InvNtt', 'MLDSA44Verifier', 'Ntt']
const contractBuilds = {
  verifier: { source: verifierSource, contract: 'MLDSA44Verifier', bindings: { keccakHelper: [219, 880, 4047, 4201, 5002, 14564] } },
  keyBlobPublisher: { source: publisherSource, contract: 'KeyBlobPublisher', bindings: {} },
  accountFactory: { source: factorySource, contract: 'AccountFactory', bindings: {
    verifier: [477, 901, 1699], coreWriter: [211, 1188, 1742], usdc: [397, 1228, 1784],
  } },
  protectedAccount: { source: accountSource, contract: 'PostQuantumAccount', bindings: {
    verifier: [803, 3311], coreWriter: [224, 1053], usdc: [1605, 3233],
  } },
}
const roles = ['keccakHelper', ...Object.keys(contractBuilds)]

class VerificationError extends Error {}

function requireProof(condition, message) {
  if (!condition) throw new VerificationError(message)
}

function remainingTime(deadline) {
  const remaining = Math.floor(deadline - performance.now())
  requireProof(remaining > 0, 'Contract verification timed out.')
  return remaining
}

function readText(path, limit, description, deadline) {
  remainingTime(deadline)
  let file
  try {
    file = openSync(path, constants.O_RDONLY | constants.O_NONBLOCK)
    const stat = fstatSync(file)
    requireProof(stat.isFile() && stat.size > 0 && stat.size <= limit, `Invalid ${description} size.`)
    const bytes = Buffer.alloc(stat.size)
    let offset = 0
    while (offset < bytes.length) {
      remainingTime(deadline)
      const count = readSync(file, bytes, offset, bytes.length - offset, null)
      requireProof(count > 0, `Incomplete ${description}.`)
      offset += count
    }
    requireProof(fstatSync(file).size === stat.size, `Changed ${description}.`)
    remainingTime(deadline)
    return new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(bytes)
  } catch (error) {
    if (error instanceof VerificationError) throw error
    throw new VerificationError(`Cannot read ${description}.`)
  } finally {
    if (file !== undefined) closeSync(file)
  }
}

function hasFields(value, fields) {
  return value !== null && typeof value === 'object' && !Array.isArray(value) &&
    Object.keys(value).length === fields.length && fields.every(field => Object.hasOwn(value, field))
}

function readManifest(path, deadline) {
  const content = readText(path, maxManifestBytes, 'deployment manifest', deadline)
  let manifest
  try { manifest = JSON.parse(content) } catch { throw new VerificationError('Invalid deployment manifest JSON.') }
  requireProof(hasFields(manifest, ['chainId', 'blockNumber', 'blockHash', 'contracts']) && manifest.chainId === 999 &&
    Number.isSafeInteger(manifest.blockNumber) && manifest.blockNumber > 0 && typeof manifest.blockHash === 'string' &&
    /^0x[0-9a-f]{64}$/i.test(manifest.blockHash) && BigInt(manifest.blockHash) > 0n && hasFields(manifest.contracts, roles),
    'Expected a HyperEVM mainnet manifest with all five contracts.')
  const seen = new Set()
  for (const role of roles) {
    const entry = manifest.contracts[role]
    requireProof(hasFields(entry, ['address', 'code']) && typeof entry.address === 'string' && /^0x[0-9a-f]{40}$/i.test(entry.address) &&
      BigInt(entry.address) > 0n && typeof entry.code === 'string' && entry.code.length <= 2 + maximumRuntimeBytes * 2 &&
      /^0x(?:[0-9a-f]{2})+$/i.test(entry.code), `Invalid deployment entry for ${role}.`)
    entry.address = entry.address.toLowerCase()
    entry.code = entry.code.toLowerCase()
    requireProof(!seen.has(entry.address), 'Deployment contract addresses must be distinct.')
    seen.add(entry.address)
  }
  return manifest.contracts
}

function callCompiler(compiler, args, input, deadline, limit) {
  const timeout = remainingTime(deadline)
  try {
    const result = execFileSync(compiler, args, { cwd: root, input, encoding: 'utf8', timeout, maxBuffer: limit,
      killSignal: 'SIGKILL', stdio: ['pipe', 'pipe', 'pipe'] })
    remainingTime(deadline)
    return result
  } catch (error) {
    if (error instanceof VerificationError || error?.code === 'ETIMEDOUT') throw new VerificationError('Contract verification timed out.')
    if (error?.code === 'ENOENT') throw new VerificationError('Solidity 0.8.30 is required on PATH or through SOLC.')
    throw new VerificationError('The Solidity compiler did not complete successfully.')
  }
}

function compile(compiler, deadline) {
  const version = callCompiler(compiler, ['--version'], undefined, deadline, 8_192)
  requireProof(/^Version: 0\.8\.30\+commit\.73712a01(?:\.[\w.-]+)?\s*$/m.test(version),
    `Expected Solidity ${compilerVersion}.`)
  const source = path => ({ content: readText(join(root, path), maxSourceBytes, 'contract source', deadline) })
  const sources = Object.fromEntries([publisherSource, factorySource, accountSource].map(path => [path, source(path)]))
  // Preserve the source-unit names recorded in Solidity metadata for exact deployed bytecode.
  for (const name of verifierDependencies) sources[`${vendorSourceUnit}/${name}.sol`] = source(`${vendor}/src/${name}.sol`)
  const input = JSON.stringify({ language: 'Solidity', sources, settings: {
    evmVersion: 'cancun', viaIR: true, optimizer: { enabled: true, runs: 10_000 }, metadata: { bytecodeHash: 'ipfs' },
    remappings: [], libraries: {}, outputSelection: { '*': { '*': ['evm.deployedBytecode.object', 'evm.deployedBytecode.immutableReferences'] } },
  } })
  const output = callCompiler(compiler, ['--standard-json'], input, deadline, maxCompilerBytes)
  let compiled
  try { compiled = JSON.parse(output) } catch { throw new VerificationError('Invalid Solidity compiler output.') }
  requireProof(compiled?.contracts && !compiled.errors?.some(diagnostic => diagnostic.severity === 'error'),
    'The pinned contract sources failed to compile.')
  return compiled.contracts
}

function executableRuntime(compiled, build, addresses) {
  const { object, immutableReferences } = compiled[build.source]?.[build.contract]?.evm?.deployedBytecode ?? {}
  requireProof(typeof object === 'string' && object.length <= maximumRuntimeBytes * 2 && /^(?:[0-9a-f]{2})+$/.test(object) &&
    immutableReferences && typeof immutableReferences === 'object' && !Array.isArray(immutableReferences),
    `Invalid compiled runtime for ${build.contract}.`)
  const compiledGroups = Object.values(immutableReferences).map(group => {
    requireProof(Array.isArray(group) && group.every(({ start, length }) => Number.isSafeInteger(start) && start >= 0 && length === 32),
      `Invalid immutable reference in ${build.contract}.`)
    return JSON.stringify(group.map(({ start }) => start).sort((a, b) => a - b))
  }).sort()
  const bindingGroups = Object.values(build.bindings).map(group => JSON.stringify(group)).sort()
  requireProof(JSON.stringify(compiledGroups) === JSON.stringify(bindingGroups), `Unexpected immutable layout for ${build.contract}.`)
  const bytes = Buffer.from(object, 'hex')
  for (const [binding, positions] of Object.entries(build.bindings)) {
    const word = Buffer.from(addresses[binding].slice(2).padStart(64, '0'), 'hex')
    for (const start of positions) {
      const slot = bytes.subarray(start, start + word.length)
      requireProof(slot.length === word.length && slot.every(byte => byte === 0), `Invalid immutable slot in ${build.contract}.`)
      word.copy(bytes, start)
    }
  }
  return `0x${bytes.toString('hex')}`
}

function verify(path, compiler, deadline) {
  const manifest = readManifest(path, deadline)
  const shippedHelper = readText(join(root, vendor, 'helpers/f1600_170.hex'), maxSourceBytes, 'Keccak helper', deadline)
    .trim().replace(/^0x/i, '').toLowerCase()
  requireProof(/^[0-9a-f]{43244}$/.test(shippedHelper), 'Invalid pinned Keccak helper bytecode.')
  requireProof(`0x${shippedHelper}` === manifest.keccakHelper.code, 'Runtime bytecode differs for keccakHelper.')

  const compiled = compile(compiler, deadline)
  const addresses = { keccakHelper: manifest.keccakHelper.address, verifier: manifest.verifier.address, coreWriter, usdc: nativeUsdc }
  for (const [role, build] of Object.entries(contractBuilds)) {
    remainingTime(deadline)
    requireProof(executableRuntime(compiled, build, addresses) === manifest[role].code, `Runtime bytecode differs for ${role}.`)
  }
  remainingTime(deadline)
  process.stdout.write('All five HyperEVM mainnet runtimes match the supplied deployment manifest.\n')
}

try {
  const args = process.argv.slice(2)
  if (args.length === 1 && args[0] === '--help') {
    process.stdout.write('Usage: node scripts/verify.mjs [deployment.json]\nDefaults to deployments/mainnet.json. Use Solidity 0.8.30 via PATH or SOLC.\n')
  } else {
    requireProof(args.length < 2 && (args.length === 0 || !args[0].startsWith('-')), 'Usage: node scripts/verify.mjs [deployment.json]')
    const path = args.length === 1 ? resolve(args[0]) : join(root, 'deployments/mainnet.json')
    verify(path, process.env.SOLC || 'solc', performance.now() + durationMs)
  }
} catch (error) {
  process.stderr.write(`${error instanceof VerificationError ? error.message : 'Could not verify contract bytecode.'}\n`)
  process.exitCode = 1
}
