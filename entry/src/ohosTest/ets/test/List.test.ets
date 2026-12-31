import abilityTest from './Ability.test';
import nativeEngineTest from './NativeEngine.test';
import dataAndServiceTest from './DataAndService.test';

export default function testsuite() {
  abilityTest();
  nativeEngineTest();
  dataAndServiceTest();
}
