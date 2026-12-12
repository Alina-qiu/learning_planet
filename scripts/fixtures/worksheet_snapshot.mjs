// A saved parent-authored explanation long enough to span multiple A4 pages.
export const longExplanation = Array.from({length: 80}, (_, index) =>
  `第${index + 1}组。先在数轴上找到起点，按第二个加数向右移动，再用减法回算，检查是否回到原来的位置。`
).join('') + '核对结束。';

export const snapshot = {
  id: '10000000-0000-0000-0000-000000000001', created_at: '2026-09-17T08:00:00Z',
  config: { title: '数学与拼音每日练习', include_answers: true, include_explanations: true },
  items: [
    { question_id: 'q1', prompt: '小明有12支铅笔，又买了8支。他一共有多少支铅笔？请列式计算。', review_kind: 'question', accepted_answers: ['20'], explanation: '12 + 8 = 20，用加法求总数。' },
    { question_id: 'q2', prompt: '银行', review_kind: 'pinyin', pronunciation_context: '我去银行存钱。', accepted_answers: ['yín háng'], explanation: '“行”在银行中读 háng。' },
    { question_id: 'q3', prompt: '绿叶', review_kind: 'pinyin', pronunciation_context: '春天的树上长满了绿叶。', accepted_answers: ['lǜ yè'], explanation: '注意 ü 的书写及第四声。' },
  ],
};
