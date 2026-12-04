#!/usr/bin/env python3
"""Offline integration: compile the production helper/stage with a separate bundle
ID and a compile-time-only private temporary Applications root. No real settings,
Codex CLI, installed app, GitHub mutation, or user task is used.
"""
from pathlib import Path
import argparse, hashlib, importlib.util, json, os, plistlib, shutil, subprocess, tempfile, time

ROOT = Path(__file__).resolve().parent.parent
spec=importlib.util.spec_from_file_location('build_clt',ROOT/'scripts/build-clt.py')
build_clt=importlib.util.module_from_spec(spec);spec.loader.exec_module(build_clt)
SDK=str(build_clt.sdk_path())
ID = 'com.example.CodexQuotaMenuBar.UpdateFixture'


def run(args, **kwargs):
    result = subprocess.run(list(map(str,args)), text=True, capture_output=True, **kwargs)
    if result.returncode:
        raise RuntimeError(f'{args}: exit {result.returncode}\n{result.stdout}\n{result.stderr}')
    return result


def main():
    p=argparse.ArgumentParser();p.add_argument('--output',type=Path,required=True);p.add_argument('--quarantined-negative',action='store_true');args=p.parse_args()
    output=args.output.resolve();output.mkdir(parents=True,exist_ok=True)
    root=Path(tempfile.mkdtemp(prefix='quota-update-fixture-')).resolve()
    root.chmod(0o700)
    work=output/'compile';work.mkdir(exist_ok=True)
    common=['xcrun','swiftc','-swift-version','5','-sdk',SDK,'-module-cache-path',work/'modules','-D','UPDATE_INSTALLER_TEST','Sources/UpdateInstallation.swift']
    for name,src in [('helper','Helpers/UpdateInstallerMain.swift'),('fixture','Tests/UpdateFixtureApp.swift'),('stage','Tests/UpdateFixtureStage.swift')]:
        result=run(common+[src,'-o',work/name],cwd=ROOT);(work/(name+'.log')).write_text(result.stdout+result.stderr)
        run(['codesign','--force','--sign','-',work/name])
    shutil.copy2(work/'helper',root/'helper')
    helper=root/'helper'
    apps=root/'Applications';apps.mkdir()
    target=apps/'Codex Quota.app'
    def bundle(destination,version,behavior='success'):
        (destination/'Contents/MacOS').mkdir(parents=True)
        shutil.copy2(work/'fixture',destination/'Contents/MacOS/Fixture')
        info={'CFBundleIdentifier':ID,'CFBundleExecutable':'Fixture','CFBundleName':'Codex Quota Update Fixture','CFBundlePackageType':'APPL','CFBundleVersion':'1','CFBundleShortVersionString':version.split('-')[0],'CodexQuotaReleaseVersion':version,'CodexQuotaUpdateProtocol':1,'LSMinimumSystemVersion':'13.0','LSUIElement':True,'FixtureBehavior':behavior}
        (destination/'Contents/Info.plist').write_bytes(plistlib.dumps(info))
        run(['codesign','--force','--sign','-',destination]);run(['codesign','--verify','--deep','--strict',destination])
    results=[]
    for scenario in (['translocation'] if args.quarantined_negative else ['success','crash','noack','abort']):
        if target.exists():shutil.rmtree(target)
        bundle(target,'1.0.0')
        source=root/('source-'+scenario);source.mkdir()
        bundle(source/'Codex Quota.app','1.0.1-dev',scenario if scenario in ['crash','noack'] else 'success')
        image=root/(scenario+'.local-build')
        image.write_text('locally compiled fixture; never downloaded or quarantined\n')
        workspace=Path(tempfile.mkdtemp(prefix='codex-quota-update-')).resolve();workspace.chmod(0o700)
        if args.quarantined_negative:
            image=root/(scenario+'.dmg')
            run(['hdiutil','create','-quiet','-fs','HFS+','-format','UDZO','-srcfolder',source,image])
            stage=run([work/'stage','stage',image,target,'v1.0.1-dev',workspace]);(output/(scenario+'-stage.txt')).write_text(stage.stdout+stage.stderr)
        else:
            # Locally compiled inputs, plus a compile-time-only absent-quarantine
            # test seam. No existing quarantine attribute is ever deleted.
            run(['ditto',source/'Codex Quota.app',workspace/'Codex Quota.app'])
        quarantine=subprocess.run(['xattr','-p','com.apple.quarantine',str(workspace/'Codex Quota.app')],capture_output=True,text=True).stdout.strip()
        assert bool(quarantine)==args.quarantined_negative
        before=target.stat().st_ino
        run(['open','-n','-a',target,'--args','--fixture-update',workspace,helper,'v1.0.1-dev',scenario])
        deadline=time.monotonic()+55
        status=None;transaction=None
        while time.monotonic()<deadline:
            matches=list(apps.glob('.CodexQuota-update-*/transaction.json'))
            for candidate in matches:
                record=json.loads(candidate.read_text())
                if record.get('tag')=='v1.0.1-dev' and candidate.stat().st_mtime >= image.stat().st_mtime:
                    status=record['status'];transaction=candidate
            if status and any(s in status for s in ['launch acknowledged','rolled back','aborted before']):break
            time.sleep(.1)
        events=(root/'events.txt').read_text() if (root/'events.txt').exists() else ''
        if scenario=='success':
            assert status and 'launch acknowledged' in status, (scenario,status,events)
            assert plistlib.loads((target/'Contents/Info.plist').read_bytes())['CodexQuotaReleaseVersion']=='1.0.1-dev'
            assert target.stat().st_ino!=before
            assert 'new-acknowledged' in events
        elif scenario in ['crash','noack','translocation']:
            assert status and 'rolled back' in status,(scenario,status,events)
            assert target.stat().st_ino==before
            assert plistlib.loads((target/'Contents/Info.plist').read_bytes())['CodexQuotaReleaseVersion']=='1.0.0'
        else:
            assert status and 'aborted' in status,(scenario,status,events)
            assert target.stat().st_ino==before
        time.sleep(3.5) # fixture processes exit normally; do not kill any installed app
        events=(root/'events.txt').read_text()
        if scenario in ['crash','noack','translocation']: assert 'old-recovered' in events,events
        target_quarantine=subprocess.run(['xattr','-p','com.apple.quarantine',str(target)],capture_output=True,text=True).stdout.strip()
        recovery_bundle=transaction.parent/'Codex Quota.app'
        recovery_quarantine=subprocess.run(['xattr','-p','com.apple.quarantine',str(recovery_bundle)],capture_output=True,text=True).stdout.strip()
        if args.quarantined_negative: assert recovery_quarantine or target_quarantine
        else: assert not quarantine, 'local fixture unexpectedly quarantined'
        run(['codesign','--verify','--deep','--strict',target])
        result={'targetQuarantine':target_quarantine,'recoveryQuarantine':recovery_quarantine,'transactionRecord':json.loads(transaction.read_text()),'scenario':scenario,'status':status,'target':str(target),'originalInode':before,'finalInode':target.stat().st_ino,'quarantine':quarantine,'transaction':str(transaction),'events':events}
        results.append(result);(output/(scenario+'.json')).write_text(json.dumps(result,indent=2)+'\n')
        (root/'events.txt').unlink(missing_ok=True)
        print('PASS:',scenario,status,flush=True)
    # The exact production directory policy is still enforced in the test build.
    outside=root/'outside.app';bundle(outside,'1.0.0')
    denial=subprocess.run([str(work/'stage'),'validate',str(outside)],capture_output=True,text=True)
    assert denial.returncode!=0
    results.append({'scenario':'outside-root-refused','returncode':denial.returncode})
    (output/'report.json').write_text(json.dumps({'root':str(root),'tests':results,'scope':'offline production helper core with compile-time-only local absent-quarantine input seam, separate bundle ID/root; separate quarantine stage/blocked launch evidence is not a successful internet-update test; no production preferences, CLI or app touched'},indent=2)+'\n')
    shutil.rmtree(root)
    print('Removed private fixture root:',root,flush=True)
    print('Integration evidence:',output/'report.json',flush=True)

if __name__=='__main__':main()
