# [WORKBOOK_TEST_VECTORS]

Fixtures are independent, preexisting workbook files, not files the code under test wrote.

| [INDEX] | [FIXTURE]                                 | [SOURCE]                                                 | [LICENSE]         |
| :-----: | :---------------------------------------- | :------------------------------------------------------- | :---------------- |
|  [01]   | `date.xls`, `date.xlsb`, `date.ods`       | [Calamine `9a0d474ac4` tests/][calamine]                 | MIT               |
|  [02]   | `excel97_password.xls`, `excel97_xor.xls` | [msoffice-crypto `76fb5a5b43` tests/fixtures/][msoffice] | Apache-2.0 or MIT |

Upstream msoffice-crypto states that generated program output carries no license.

[ORACLES]:
- Calamine fixtures follow [upstream assertions][calamine-test]: A1 is 2021-01-01, and A3 is the documented elapsed time
- Fixtures from msoffice-crypto follow [independent Excel COM checks][msoffice-check] with password `testpass`
  - RC4 file carries the Excel 97 fixture sentence, and XOR file carries the unencrypted fixture sentence

[calamine]: https://github.com/tafia/calamine/tree/9a0d474ac443a50124a7690ed3c886014fbb61fe/tests
[calamine-test]: https://github.com/tafia/calamine/blob/9a0d474ac443a50124a7690ed3c886014fbb61fe/tests/test.rs
[msoffice]: https://github.com/Slurp9187/msoffice-crypto/tree/76fb5a5b43351d1e4dea3723c722fb8650fd81be/tests/fixtures
[msoffice-check]: https://github.com/Slurp9187/msoffice-crypto/blob/76fb5a5b43351d1e4dea3723c722fb8650fd81be/tools/office_com_check_binary.ps1

MIT license notices of both sources follow:

```text
The MIT License (MIT)

Copyright (c) 2016 Johann Tuffe

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.  IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
```

```text
MIT License

Copyright (c) 2026 Slurp9187

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
```
